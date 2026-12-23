# vps-apps

[![ci](https://github.com/RareCloudio/vps-apps/actions/workflows/ci.yml/badge.svg)](https://github.com/RareCloudio/vps-apps/actions/workflows/ci.yml)

vps-apps installs one app on a fresh Ubuntu 24.04 server and sets up the server around it, with HTTPS and an admin account, in a few minutes. The app is a Docker server, a Node.js or Python server for your own app, or n8n, Nextcloud, Forgejo, WordPress, Uptime Kuma, Grafana, Open WebUI, Qdrant, PostgreSQL, MariaDB, Valkey or Coolify, Hermes Agent, an AI agent you talk to on Telegram, Discord or Slack, or a self-hosted runner for GitHub Actions or GitLab CI.

It is made for the stock Ubuntu 24.04 image on a server whose public IPv4 address is on its own network card, as on most VPS and cloud servers. The installer installs Docker and everything else it needs by itself.

You get:

- **A firewall.** Only SSH, 80 and 443 accept connections from outside, plus the port an app opens for itself (2222 for Git over SSH on Forgejo, 5432 on PostgreSQL, 3306 on MariaDB, 6379 on Valkey) and any port you open with `rc port open <port>`. That holds for services on the server and for ports that containers publish alike. The firewall covers IPv6 too when the server has it.
- **A locked-down base.** SSH password login is turned off at install only when root's `/root/.ssh/authorized_keys` holds a plain key that sshd accepts; otherwise password login is turned on, root included (see [One app per fresh server](#one-app-per-fresh-server)). A fail2ban jail watches SSH, security updates install themselves, container logs are rotated, and dangling images and old build cache are pruned every week.
- **HTTPS with no setup.** A reverse proxy gets and renews Let's Encrypt certificates for the app, and for any container that carries two labels. It requests them with the account email abuse@rarecloud.io.
- **A sensible machine.** Swap sized from your RAM, time sync on, kernel hardening applied.
- **The `rc` command.** Status, logs, updates, ports and domains in one short command.

## Two ways to use it

- **On your own server.** Anyone can run `install.sh` by hand, as root, on a fresh Ubuntu 24.04 server: see [Run it](#run-it).
- **On a RareCloud server.** [RareCloud](#made-for-rarecloud) runs the same installer from a first-boot recipe in its hosting panel, so a customer who orders a server with an app gets it ready without typing anything: see [Install at first boot](#install-at-first-boot).

Both ways run the same `install.sh`, from a commit of the `stable` branch. The recipe adds only what an unattended first boot needs: it fills in the server's own address, tries a failed install again every minute, and deletes the password file at the end.

Already have a server with an app on it? Find your app in [the table below](#the-apps-at-a-glance) for the first login, and follow the link to its section.

## One app per fresh server

vps-apps is made for a new server that runs nothing else yet, and it installs one app per server. On a server that is already in use, the installer would, among other things:

- close every other inbound port: only 22, 80, 443, the ports sshd listens on, the port the app opens for itself and the ports you open with `rc port open` stay reachable from outside;
- change how SSH logs in: when root's `/root/.ssh/authorized_keys` holds a plain key that sshd accepts, password login goes off and root logs in by key only; otherwise password login is turned on, root included. On images where the key belongs to another user (such as `ubuntu`) and root's file only holds a `command=` line, password login is turned on, so put your key in root's file first;
- take ports 80 and 443 for its proxy;
- add a swap file, install Docker from Docker's own repository and replace Docker's daemon settings;
- change kernel settings, such as reverse path filtering, and turn on automatic security updates, a fail2ban jail for SSH and time sync.

Running `install.sh` again on a server where an app is ready installs nothing, even with another `--app`: it sees that the server is ready and stops. For a second app, use a second server.

## The apps at a glance

| `--app` | What you get | First login |
| --- | --- | --- |
| [`docker`](#docker) | Docker Engine with Compose, an HTTPS proxy for your own containers, and a landing page that shows how to publish one | No app login: SSH as root |
| [`n8n`](#n8n) (`--mode starter`, the default) | n8n, the workflow automation tool, on Postgres | Your `--admin-email` and your password |
| [`n8n`](#n8n) (`--mode pro`) | n8n in queue mode with Valkey and two workers, for heavier workflows | Your `--admin-email` and your password |
| [`nextcloud`](#nextcloud) | Nextcloud files, with Calendar and Contacts, on Postgres and Valkey | `admin` and your password |
| [`forgejo`](#forgejo) | Forgejo, a self-hosted Git service, with Git over SSH on port 2222 | `gitadmin` and your password |
| [`wordpress`](#wordpress) | WordPress on MariaDB, with WP-CLI | `admin` and your password, at `/wp-admin/` |
| [`uptimekuma`](#uptimekuma) | Uptime Kuma 2, uptime monitoring and status pages | `admin` and your password |
| [`grafana`](#grafana) | Grafana with Loki for logs, Tempo for traces, Prometheus for metrics and a dashboard for the server | `admin` and your password |
| [`openwebui`](#openwebui) | Open WebUI, a chat interface for AI models from a provider or from Ollama | Your `--admin-email` and your password |
| [`qdrant`](#qdrant) | Qdrant, the vector database, with its REST API and dashboard | An API key generated on the server, shown on the [server page](#the-server-page) |
| [`postgresql`](#postgresql) | PostgreSQL 18 with pgvector, open on port 5432 over TLS only | User `admin` with a password generated on the server, shown on the server page |
| [`mariadb`](#mariadb) | MariaDB 12.3, open on port 3306 over TLS only | User `admin` with a password generated on the server, shown on the server page |
| [`valkey`](#valkey) | Valkey 9, for queues, caches and sessions, open on port 6379 over TLS only | User `app` with a password generated on the server, shown on the server page |
| [`nodejs`](#nodejs) | Node.js 26 (the LTS line) and PM2, for your own app, deployed with `git pull` and served over HTTPS | No app login: SSH as `node`, with root's key |
| [`python`](#python) | Python 3.15 (the current stable line) with uv, for your own app (FastAPI, Flask, Django or any other that serves HTTP), deployed with `git pull` and served over HTTPS | No app login: SSH as `python`, with root's key |
| [`ghrunner`](#ghrunner) | A GitHub Actions self-hosted runner | The server page, where you register the runner |
| [`glrunner`](#glrunner) | GitLab Runner with the Docker executor | The server page, where you register the runner |
| [`coolify`](#coolify) | Coolify 4, a self-hosted platform that deploys your apps, databases and services from Git or Docker images | Your `--admin-email` and your password |
| [`hermes`](#hermes) | Hermes Agent by Nous Research, an AI agent you talk to on Telegram, Discord or Slack, and in its Webapp at `/app/` on your server's address once you set up a sign-in | The server page at `/_server/`, where you set its AI provider, chat bots and the Webapp's sign-in |

"Your password" is the one in `--password-file`, the password chosen for the server when it installs at first boot. Your `--admin-email` is `admin@<your host>` when it is not given. When an app does not accept your password, a strong one is generated and saved to `/root/vps-apps-credentials.txt`. The server page logs in with the server's root password. [The apps](#the-apps) has the details of each.

## Run it

On a fresh Ubuntu 24.04 server, as root. Releases are the commits of the `stable` branch. Download the one it points at now, by its full commit SHA, so the code's directory says which release the server runs. `git` is on Ubuntu's server image; if yours lacks it, `apt-get install -y git` first:

```bash
VERSION="$(git ls-remote https://github.com/RareCloudio/vps-apps refs/heads/stable | cut -f1)"
if [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
  mkdir -p /opt/vps-apps && cd /opt/vps-apps &&
    curl -fsSL "https://codeload.github.com/RareCloudio/vps-apps/tar.gz/$VERSION" | tar -xz &&
    chmod 0700 "vps-apps-$VERSION" &&
    mv "vps-apps-$VERSION" "$VERSION" && echo "downloaded $VERSION"
else
  echo "could not read the stable commit; stop here and try again" >&2
fi

(umask 077; printf '%s' 'your-admin-password' > /root/admin-password)

"/opt/vps-apps/$VERSION/install.sh" --app n8n --host n8n.example.com --ip 203.0.113.10 \
  --password-file /root/admin-password --admin-email you@example.com
```

The installer keeps its settings in `/etc/vps-apps/app.env` and points `/opt/vps-apps/current` at its code, which is what `rc` uses later.

Arguments:

| Argument | Meaning |
| --- | --- |
| `--app` | `docker`, `n8n`, `nextcloud`, `forgejo`, `wordpress`, `uptimekuma`, `grafana`, `openwebui`, `qdrant`, `postgresql`, `mariadb`, `valkey`, `nodejs`, `python`, `ghrunner`, `glrunner`, `coolify` or `hermes` |
| `--host` | A domain name for this server, in lowercase. Point its A record at the server. The installer waits up to five minutes for the name to resolve before it asks for a certificate. |
| `--ip` | The server's public IPv4 address |
| `--password-file` | Required for every app. A file with the admin password, for the app's first login: the n8n owner, the Open WebUI admin and the Coolify root user (all your `--admin-email`), the user `admin` in Nextcloud, WordPress, Uptime Kuma and Grafana, and the user `gitadmin` in Forgejo. The runner apps, Hermes Agent, Qdrant, PostgreSQL, MariaDB and Valkey have a [server page](#the-server-page) whose login is the server's root password; they keep this password's hash only for a server whose root account has no password. The Docker, Node.js and Python apps do not use it, and Qdrant's API key and the PostgreSQL, MariaDB and Valkey passwords are always generated on the server. Delete it once the install is ready. |
| `--mode` | n8n only: `starter` (default) or `pro` |
| `--admin-email` | Optional. The n8n owner login, the Open WebUI admin login, the Coolify login, and the WordPress and Nextcloud admin's email. Without it, or when it is not a plain address, it is `admin@<your host>`. |

It exits 0 when the app is ready, 1 when a step failed (run it again, finished steps are skipped), 2 for bad arguments and 3 on any other OS than Ubuntu 24.04.

Watch it work at `http://<server ip>/.well-known/app-status`, or at `http://<server ip>/.well-known/rarecloud-app-status`, the path servers installed by earlier releases answer on, which keeps working. It answers from the proxy step on (a refused connection before that is normal). It says `installing`, `ready`, or `failed:<step>`. The same status and a link to your server show when you log in over SSH.

### Troubleshoot an install

If the status says `failed:<step>`, read the install log on the server as root:

```bash
tail -n 100 /var/log/vps-apps-install.log
```

If the proxy is not up yet, read the status file directly on the server:

```bash
cat /var/lib/vps-apps/public/.well-known/app-status
```

A server installed by an earlier release, or by a first-boot recipe rendered before this name, keeps the status in `rarecloud-app-status` in the same directory instead; while that file is there, it is the one to read. `rc update` moves it to the new name once the installer is done.

`rc status` prints the same status from the firewall step on and, once the app's containers exist, their state; `rc logs` follows the app's logs. Both are separate from the install log above.

After fixing the reported problem, rerun the original `install.sh` command with the same release, arguments and password file. Finished steps are skipped. A `failed:ready-check` status means the final HTTPS health check failed; that check runs again on a retry even when every step has finished.

On a server that installed itself at first boot, the installer retries on its own every minute, for up to 45 minutes or 30 attempts. Its own messages are in `journalctl -u vps-apps-install.service`. When it finishes or gives up it deletes the password file, so you cannot rerun it with the same arguments: reinstall the server with the app from your hosting panel, or contact your provider with the end of the install log.

## Install at first boot

A hosting panel can install the app while it creates the server. `bin/render-recipe` prints the script for that, a first-boot recipe, one per app (and one per n8n mode):

```bash
bin/render-recipe --app nextcloud > nextcloud-recipe.sh
bin/render-recipe --app n8n --mode pro > n8n-pro-recipe.sh
```

The recipe is a POSIX `sh` script, written for [Virtualizor](https://www.virtualizor.com/) recipes, where the panel runs it once as root on the new server. Three values are left in it for the panel to fill in when it creates the server:

| Token | What the panel puts there |
| --- | --- |
| `{{vps_hostname}}` | The server's name, which becomes `--host`. Its A record must point at the server |
| `{{root_pass}}` | The password chosen for the server, which becomes the content of `--password-file` |
| `{{username}}` | The customer's email, which becomes `--admin-email` when it is a plain address |

The recipe itself needs no internet and installs nothing. It writes those values to root-only files and leaves a systemd timer behind. The timer runs a bootstrap that downloads the code and runs `install.sh` from it, with the arguments above and the server's own public IPv4 address (on a server with a second, private network card, the public one). A failed run is tried again every minute, for up to 45 minutes or 30 attempts. When the install is ready, or when it gives up, the bootstrap destroys the password file and switches the timer off.

On its first attempt the bootstrap asks GitHub which commit the `stable` branch points at, and every later attempt on the same server installs that same commit, even if `stable` moves in the meantime. As with an install by hand, the code lands in `/opt/vps-apps/<commit>` and `/opt/vps-apps/current` points at it. A recipe rendered with `--version <full commit sha>` installs that commit instead.

So a new release needs no change in the panel: once a commit is on `stable`, every server created after that installs it. The recipe text changes only when the recipe itself must change, which is rare (see [CONTRIBUTING.md](CONTRIBUTING.md#releases-and-the-first-boot-recipe)). Servers already installed keep the code they were installed with until [they are moved](#move-a-server-to-newer-code).

The status page is the same as for an install by hand: `http://<server ip>/.well-known/app-status` (or the older path, `/.well-known/rarecloud-app-status`) says `installing`, `ready` or `failed:<step>`. The bootstrap adds a few statuses of its own: `failed:download` (GitHub could not say which commit is on `stable`, or the commit could not be downloaded), `failed:args` (a value from the panel is not valid, the server has no IPv4 address yet, or `install.sh` does not know the app), `failed:os` (not Ubuntu 24.04), `failed:timeout` and `failed:install` (an attempt failed before any step said why). A `failed` status can still turn into `ready` while the bootstrap retries. [Troubleshoot an install](#troubleshoot-an-install) says where to look when it does not.

When the bootstrap is done, ready or failed for good, it writes `/var/lib/vps-apps/finished`, for software on the server that waits for the install. It holds one line, `ready`, `failed:<reason>` or `unknown`, and only root can read it. A bootstrap that gives up before it has downloaded any code writes none, so such software also needs a time limit of its own, or stops waiting once `vps-apps-install.timer` is no longer active.

Another provisioning system can run the same script if it fills in the three values first. That includes cloud-init user data, where the script also needs a `#!/bin/sh` first line. Only the Virtualizor path is tested here.

## The apps

### docker

Docker Engine with the Compose plugin, a Caddy reverse proxy with automatic HTTPS, and a landing page on your domain that shows how to publish your first container. To put your own container on a domain, join it to the `web` network and add two labels:

```yaml
labels:
  caddy: myapp.example.com
  caddy.reverse_proxy: "{{upstreams 3000}}"
```

The landing page walks through it step by step: a folder for the app, a `compose.yml` in it with `restart: unless-stopped` so the app starts again after a reboot, then `docker compose up -d`. `rc status` lists your containers next to the server's own and marks the ones that stopped, and `rc logs <container>` follows one container's logs. A port a container publishes stays closed from outside until you open it with `rc port open <port>`.

### n8n

n8n on Postgres, behind HTTPS on your domain. The owner account (your `--admin-email`, or `admin@<your host>`, with your password) is created before n8n is reachable from the internet, so nobody else can claim it. The login message over SSH shows the owner email. If your password does not meet n8n's rules (8 to 64 characters, one capital letter, one digit), a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

- `--mode starter`: n8n and Postgres.
- `--mode pro`: queue mode with Valkey and two workers, for heavier workflows. Valkey requires a password, generated on the server. Community nodes you install in **Settings** > **Community nodes** work on the workers too: each worker keeps its own copy of the packages, and a worker that starts without one installs it again. The workers have a health check, so `rc status` shows when they are ready. Nodes you copy by hand into n8n's `custom` folder are not on the workers, so in pro mode install nodes from **Settings** > **Community nodes** instead. Each worker keeps its packages in a volume of its own, without a name; a worker removed with `docker compose down` leaves its volume behind, and `docker volume prune` removes those safely: it only removes volumes that have no name and that no container uses, never the named `vps-apps-n8n_n8n_data` or `vps-apps-n8n_postgres_data`.

n8n is installed from its `stable` tag and runs on UTC (`GENERIC_TIMEZONE` and `TZ` in `/opt/vps-apps-data/n8n/.env`), with n8n's security settings for nodes, the Git node, its settings file and OAuth callbacks set explicitly in the same file. The same file keeps the settings n8n says will get a new default in a later version (unverified community nodes allowed, a 5 minute Code node timeout, the Compression node's limits) at the values they have today, so an n8n update does not change them for you. To allow only the community nodes n8n has verified, set `N8N_UNVERIFIED_PACKAGES_ENABLED=false` in that file and run `rc update`, which starts n8n again with it (`rc restart` keeps the containers as they are, so it does not read the file again).

The first login goes straight to your workflows, without n8n's "Customize n8n to you" survey. The free registration n8n offers (some paid features for free) stays in **Settings** > **Usage and plan**.

The Code node runs JavaScript. Python in the Code node needs n8n's separate task runner image, which is not installed, so n8n says at each start that it cannot start its Python task runner.

Add more domains with `rc domain add <domain>`. The newest one becomes n8n's main address, used in webhook URLs and editor links, and every earlier name keeps working.

On a server installed before n8n ran on UTC, schedules move from America/New_York to UTC once `rc update` recreates n8n: a workflow set to run at 09:00 then runs at 09:00 UTC. A workflow with its own time zone in its settings keeps it.

`rc update` keeps n8n on the major version it runs, because n8n's database migrations only go forward. When `stable` moves to a new major version, n8n moves to the newest release of its current major instead, and `rc update` says so. If that release cannot be found, n8n keeps its current image. `rc` does not move n8n to a new major version.

n8n's own database is PostgreSQL 16 (the `16-alpine` tag), and `rc update` keeps it on 16; it is part of the n8n app, separate from the [PostgreSQL app](#postgresql). The database password, n8n's encryption key and the Valkey password are generated on the server once and stay there. Back up the `vps-apps-n8n_n8n_data` and `vps-apps-n8n_postgres_data` volumes.

### nextcloud

Nextcloud on Postgres, with Valkey for caching and file locking. Nextcloud is installed and its admin account (login `admin`, with your password) is created before Nextcloud is reachable from the internet, and nobody can sign up. If your password does not meet Nextcloud's password policy (at least 10 characters, not a common or leaked password), a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

While Nextcloud installs, `occ maintenance:install` takes the database password only as a command-line argument, so the Postgres superuser password from `/opt/vps-apps-data/nextcloud/.env` is on php's command line in the Nextcloud container for as long as that one command runs, visible in the server's process list. It is used only for the install, since Nextcloud then makes its own database login with a password of its own, and it is not your admin password.

Background jobs run every five minutes in their own container (cron mode). Calendar and contacts apps on phones and computers find CalDAV and CardDAV on their own, through the standard well-known addresses.

Before Nextcloud is reachable from the internet, setup also:

- installs the Calendar and Contacts apps from Nextcloud's app store, in the newest release that supports the Nextcloud version the server runs. When the app store cannot be reached, the install still finishes; add them later on the **Apps** page, or with `rc occ app:install calendar` and `rc occ app:install contacts`. Notes, Tasks, Deck and the other apps are one click away on the same page;
- gives the admin account your `--admin-email` (or `admin@<your host>`), so calendar invitations and the password reset can reach you;
- adds the database indices Nextcloud asks for and runs its repair steps, so the **Administration** > **Overview** page has no index or mimetype warning on the first day.

The overview still shows that no default phone region is set: that is your choice (it decides how phone numbers without a country code are read), set with `rc occ config:system:set default_phone_region --value=<country code>`, for example `DE`.

`rc occ <args>` runs Nextcloud's command line, occ, in the Nextcloud container as the right user, for example `rc occ user:list` or `rc occ app:list`.

Add more domains with `rc domain add <domain>`. Nextcloud trusts and serves every name, and the newest one becomes the address in the links that background jobs write (`overwrite.cli.url`).

Nextcloud runs from its `34-apache` tag. `rc update` moves it to the newest 34.x release and never to another major version, because Nextcloud upgrades one major version at a time. Its own database is PostgreSQL 16 (the `16-alpine` tag), which `rc update` keeps on 16, separate from the [PostgreSQL app](#postgresql). Back up the `vps-apps-nextcloud_nextcloud_data` and `vps-apps-nextcloud_postgres_data` volumes.

### forgejo

Forgejo, a self-hosted Git service, on SQLite. The admin account `gitadmin` (Forgejo reserves `admin`), with your password and the email `admin@<your host>`, is created before Forgejo is reachable from the internet, and nobody can sign up. If your password is not 8 to 255 characters long, a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

Git over SSH runs on port 2222, which the installer opens in the firewall:

```bash
git clone ssh://git@<your host>:2222/<owner>/<repo>.git
```

Forgejo does not limit wrong passwords, so its sign-in page asks for a captcha, an image Forgejo draws itself. The captcha slows guessing down but does not stop it, so turn on two-factor login for the admin account in **Settings** > **Security**: then a guessed password alone does not get in. For the same reason your password works only on that page: git over HTTPS, Git LFS, the API and the package registries (their login included) take an access token in its place (make one in **Settings** > **Applications**), and git over SSH takes your key. On a server installed by an earlier release, this starts with the `rc update` that [moves it to newer code](#move-a-server-to-newer-code).

Git LFS is on. Over HTTPS, `git lfs` logs in the way git does, with your user name and an access token that can write to repositories; over SSH, it gets its login from Forgejo through your key, on port 2222. LFS files are kept in the data volume. On a server installed by an earlier release, `rc update` turns Git LFS on.

Every page needs a login. To show public repositories to visitors, set `FORGEJO_REQUIRE_SIGNIN_VIEW=false` in `/opt/vps-apps-data/forgejo/.env` and run `rc update`.

Forgejo sends no email until you give it a mail server, so password resets and notifications do not go out. Add your mail service's settings to `/opt/vps-apps-data/forgejo/.env` and run `rc update`, for example:

```bash
FORGEJO__mailer__ENABLED=true
FORGEJO__mailer__PROTOCOL=smtps
FORGEJO__mailer__SMTP_ADDR=smtp.example.com
FORGEJO__mailer__SMTP_PORT=465
FORGEJO__mailer__FROM=git@example.com
FORGEJO__mailer__USER=git@example.com
FORGEJO__mailer__PASSWD='your-smtp-password'
```

Put a value that has `$`, `#` or a space in single quotes, and write a single quote inside it as `'` (`'it's'`). Any other `FORGEJO__<section>__<KEY>` line from Forgejo's [configuration cheat sheet](https://forgejo.org/docs/v15.0/admin/config-cheat-sheet/) works the same way. Forgejo writes these values into its own `app.ini`, in the data volume, every time it starts, so removing a line later does not undo it: set the line to the old value (Forgejo's default is in the cheat sheet) and run `rc update`.

A few settings are fixed by the installer and cannot be set this way. In `apps/forgejo/compose.yml`: the locked web installer, closed sign-up, the secret key, the SQLite database, the address and domain Forgejo uses in links and clone URLs, the web port, Forgejo's own SSH server and its port, the proxies it trusts (and proxy login, which stays off), the sign-in captcha, the login needed to see pages (set through `FORGEJO_REQUIRE_SIGNIN_VIEW` above), and Git LFS with its secret and path. In `apps/forgejo/compose.expose.yml`: password logins outside the sign-in page, which stay off once Forgejo is on the internet. A line that sets one of them, however it is spelled (`GITEA__` in place of `FORGEJO__`, the section in other letters, a `__FILE` suffix), stops the installer, `rc update` and `rc domain add` with the line's number, because Forgejo would read both values in no fixed order. Remove the line and run the command again.

Without email, set a new password for the admin with Forgejo's CLI. It takes the password on the command line, so give a temporary one: Forgejo asks for a new one at the next sign-in.

```bash
cd /opt/vps-apps/current/apps/forgejo
docker compose -f compose.yml -f compose.expose.yml --env-file /opt/vps-apps-data/forgejo/.env exec forgejo forgejo admin user change-password --username gitadmin --password 'temporary-password'
```

Forgejo Actions is on, but Forgejo does not run the jobs itself: a workflow waits ("Waiting for a runner with the following label") until a Forgejo Runner is registered with it. Run the runner on another server, so jobs that run your repositories' code stay off the server that holds them, as the [Forgejo Actions administrator guide](https://forgejo.org/docs/v15.0/admin/actions/) shows.

Add more domains with `rc domain add <domain>`. The newest one becomes Forgejo's main address, used in links and clone URLs, and every earlier name keeps working.

Forgejo runs from its `15-rootless` tag, the long-term support release, which Forgejo's release schedule supports until July 2027, and `rc update` keeps it on 15. Back up the `vps-apps-forgejo_forgejo_data` volume.

### wordpress

WordPress on MariaDB. The site and its admin account (login `admin`, with your password) are set up before WordPress is reachable from the internet, so nobody else can run its installer. The admin email is your `--admin-email`, or `admin@<your host>`. Registration stays off. The proxy answers `/xmlrpc.php` with 403, because XML-RPC lets one request try hundreds of passwords; apps and plugins that use XML-RPC do not work. Log in at `https://<your host>/wp-admin/`. If your password is not 1 to 255 printable ASCII characters without a space at either end, a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

WordPress itself does not limit wrong passwords, so the installer adds a small must-use plugin of its own: after 5 wrong passwords in 10 minutes from one address, logins from that address are refused (HTTP 429) for 10 minutes, and for 20, 40, then 60 minutes when it happens again within a day. Only an administrator's login clears the count; anyone else's login leaves it as it is. It covers `wp-login.php` and application passwords, has no settings, calls no outside service and cannot be turned off from the admin. Visitors who come over IPv6 all count as one address: see [IPv6 visitors share one address](#ipv6-visitors-share-one-address). If you lock yourself out, wait, or lift every lock with WP-CLI (below): `wp transient delete --all`, and then `wp cache flush` if you added an object cache plugin (Redis or Memcached, for example), which keeps the locks in its cache instead of the database. If WordPress refuses to start after you restore the data directory, run `rc update`: it writes the plugin file the container needs. WordPress has no two-factor login of its own; a plugin adds one.

A new site has links like `https://<your host>/hello-world/` (**Settings** > **Permalinks**, **Post name**), and it comes without the Akismet and Hello Dolly plugins and the default themes it does not use, so Site Health has nothing to ask you to remove on the first day. The installer does this only on a site it installed itself, and it never deletes the active theme or its parent. The theme and plugin file editors in the admin are off, so a stolen admin login cannot write code into the site from the browser; installing and updating plugins, themes and WordPress works as usual. To turn the editors back on, set `WP_DISALLOW_FILE_EDIT=false` in `/opt/vps-apps-data/wordpress/.env` and run `rc update`. `rc update` changes none of this on a site that already runs: a site installed by an earlier release keeps its links, plugins, themes and editors.

WordPress cannot send email from this server, because there is no mail server on it: "Lost your password?" answers "The email could not be sent", and new-user and comment emails do not go out either. Add an SMTP plugin and give it the details of a mail service you use. Until then, if you lose the admin password, set a new one with WP-CLI. It asks for the password and shows what you type:

```bash
cd /opt/vps-apps/current/apps/wordpress
docker compose -f compose.yml -f compose.expose.yml --env-file /opt/vps-apps-data/wordpress/.env run --rm cli wp user update admin --prompt=user_pass --skip-email
```

WordPress runs on PHP 8.4 (the `php8.4-apache` tag) and MariaDB 12.3, its long-term support series. The database passwords and WordPress's keys and salts are generated on the server, and uploads can be up to 64 MB.

WP-CLI is included:

```bash
cd /opt/vps-apps/current/apps/wordpress
docker compose -f compose.yml -f compose.expose.yml --env-file /opt/vps-apps-data/wordpress/.env run --rm cli wp <command>
```

WordPress updates itself. `rc update` keeps PHP 8.4, MariaDB 12.3 and WP-CLI 2.x on their newest patch releases, and on a server installed by an earlier release it puts the login limit plugin in place.

WordPress has one address, your host. Moving a site to another domain changes the links stored in its database, so `rc domain add` refuses on a WordPress server. Back up the `vps-apps-wordpress_wordpress_data` and `vps-apps-wordpress_db_data` volumes.

### uptimekuma

Uptime Kuma 2 on SQLite. The admin account (login `admin`, with your password) is created before Uptime Kuma is reachable from the internet, so nobody else can claim it. If your password does not meet Uptime Kuma's rule (at least 6 characters, with two of: lowercase letters, capital letters, digits, symbols), a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

Uptime Kuma trusts the proxy's headers, so it sees each visitor's real address, and its Primary Base URL, used in notification links, is set to your domain.

Uptime Kuma takes at most 20 logins a minute, counted for everyone together rather than per address: that slows a guessing attacker down but does not stop one, and while one is at it, the same limit keeps you out too. Turn on two-factor login in **Settings** > **Security** > **2FA Settings**, so a guessed password is not enough.

Add more domains with `rc domain add <domain>`. Every name serves Uptime Kuma; a status page is shown on the names you map to it in that status page's own settings.

The first **Browser Engine** monitor starts a whole browser, Chromium, which takes about 300 MB of memory. Later ones share that browser: each check opens a page in it and closes it again.

`rc update` keeps Uptime Kuma on version 2. Moving to version 3 needs a manual migration. Uptime Kuma 2 has no backup or export page of its own, so back up the `vps-apps-uptimekuma_uptime_kuma_data` volume: it holds the monitors, the notifications and their history.

### grafana

Grafana with Loki for logs, Tempo for traces and Prometheus for metrics, plus node-exporter, so the server shows its own CPU, memory, disk and network from the start. The admin account (login `admin`, with your password) gets its password before Grafana is reachable from the internet, so Grafana's default password never works there. Nobody can sign up, and nothing shows without a login. If your password is shorter than 4 characters, is `admin` or is not printable ASCII, a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

After 5 wrong passwords in 5 minutes, Grafana refuses logins for that user name, and from the address they came from, for up to 5 minutes. So someone who keeps trying `admin` can keep you signed out for up to 5 minutes at a time, and visitors who come over IPv6 all count as one address (see [IPv6 visitors share one address](#ipv6-visitors-share-one-address)). Grafana has no two-factor login of its own, so that limit and your password are what protect the admin account: keep the password long and used nowhere else.

Grafana comes with its Prometheus, Loki and Tempo data sources and a dashboard for this server, which is also its home page. The memory limits of its containers add up to about 2.1 GB, so give it a server with at least 4 GB of memory.

Loki starts empty: until you send it logs, **Explore** shows "No logs volume available". Send logs from your other servers to `https://<your host>/loki/api/v1/push`, with the user `loki` and the password generated on the server, both in `/root/vps-apps-credentials.txt`. With [Grafana Alloy](https://grafana.com/docs/alloy/latest/set-up/install/linux/), on each Debian or Ubuntu server you want logs from, as root:

```bash
apt-get install -y gpg
mkdir -p /etc/apt/keyrings
wget -O /etc/apt/keyrings/grafana.asc https://apt.grafana.com/gpg-full.key
chmod 644 /etc/apt/keyrings/grafana.asc
echo "deb [signed-by=/etc/apt/keyrings/grafana.asc] https://apt.grafana.com stable main" > /etc/apt/sources.list.d/grafana.list
apt-get update && apt-get install -y alloy
```

Replace `/etc/alloy/config.alloy` with this, with your Grafana server's name in the `url`. It sends the server's systemd journal and the logs of its Docker containers:

```alloy
loki.relabel "journal" {
  forward_to = []
  rule {
    source_labels = ["__journal__systemd_unit"]
    target_label  = "unit"
  }
}

loki.source.journal "system" {
  forward_to    = [loki.write.rarecloud.receiver]
  relabel_rules = loki.relabel.journal.rules
  labels        = {job = "journal", host = constants.hostname}
}

discovery.docker "local" {
  host = "unix:///var/run/docker.sock"
}

discovery.relabel "containers" {
  targets = discovery.docker.local.targets
  rule {
    source_labels = ["__meta_docker_container_name"]
    regex         = "/(.*)"
    target_label  = "container"
  }
}

loki.source.docker "containers" {
  host       = "unix:///var/run/docker.sock"
  targets    = discovery.relabel.containers.output
  labels     = {job = "docker", host = constants.hostname}
  forward_to = [loki.write.rarecloud.receiver]
}

loki.write "rarecloud" {
  endpoint {
    url = "https://<your host>/loki/api/v1/push"
    basic_auth {
      username = "loki"
      password = sys.env("LOKI_PUSH_PASSWORD")
    }
  }
}
```

Then give Alloy the password: open `/etc/default/alloy` as root in an editor (`nano /etc/default/alloy`) and add the line `LOKI_PUSH_PASSWORD=<the Loki push password>`, or change it if it is there. An editor keeps the password out of your shell history, and running the steps again does not add a second line. Then make the file readable by root only, give Alloy the right to read the journal and Docker's logs, and restart it. Members of the `docker` group control Docker, which on that server is as much as root; leave out the `docker` group and the `discovery.docker`, `discovery.relabel` and `loki.source.docker` blocks if you only want the journal.

```bash
chmod 600 /etc/default/alloy
usermod -aG adm,systemd-journal,docker alloy
systemctl enable alloy && systemctl restart alloy
```

That push address is the only part of Loki on the internet. Loki's query API, Tempo's and Prometheus answer only inside the server, where Grafana reads them. Loki keeps logs for 15 days and has no limit by size, so the disk it uses grows with how much you send. It takes up to 0.25 MB of logs a second, about 21 GB of log text a day, which it stores compressed; a client that sends faster is refused (HTTP 429). Alloy then sends the same logs again, waiting longer each time, and after 10 tries it drops them, so a server that keeps sending faster than the limit loses log lines. A server's journal and container logs are usually well under 1 GB a day, so that fits many servers. To take more, set `LOKI_INGESTION_RATE_MB` (in MB a second) in `/opt/vps-apps-data/grafana/.env` and run `rc update`, after reading how Loki and Tempo share the disk, below. A server installed by an earlier release keeps its limit of 4 MB a second, and the setting does not change it there. Prometheus keeps metrics for 15 days and at most 4 GB.

Tempo takes traces over OTLP, the OpenTelemetry protocol, at `https://<your host>/v1/traces`, with the user `tempo` and a password generated on the server, both in `/root/vps-apps-credentials.txt`. Every OpenTelemetry SDK, the OpenTelemetry Collector and Grafana Alloy can send there, over HTTPS (OTLP over gRPC is not offered). Traces show in Grafana under **Explore** with the **Tempo** data source, and a span links to its logs in Loki: the lines that hold its trace ID, from the container named like the span's service.

For an app instrumented with an OpenTelemetry SDK, set these in the app's environment. Make the `Authorization` value on the Grafana server, as root, where the command reads the password from the credentials file, so it never reaches your shell history (and the server's `base64` takes `-w0`, which macOS's does not): `sed -n 's/^Tempo push password: //p' /root/vps-apps-credentials.txt | tr -d '\n' | sed 's/^/tempo:/' | base64 -w0`. The `%20` is a space, as the variable's format wants it; the server takes traces only, so the last two lines keep the SDK from sending metrics and logs there:

```bash
OTEL_SERVICE_NAME=checkout
OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=https://<your host>/v1/traces
OTEL_EXPORTER_OTLP_TRACES_PROTOCOL=http/protobuf
OTEL_EXPORTER_OTLP_TRACES_HEADERS=Authorization=Basic%20<the base64 value>
OTEL_METRICS_EXPORTER=none
OTEL_LOGS_EXPORTER=none
```

To send the traces of several apps on another server through one Alloy, point their SDKs at `http://127.0.0.1:4318` with no password, and add this to the Alloy config above, with `TEMPO_PUSH_PASSWORD=<the Tempo push password>` in `/etc/default/alloy` next to the Loki one:

```alloy
otelcol.receiver.otlp "local" {
  http {
    endpoint = "127.0.0.1:4318"
  }
  output {
    traces = [otelcol.processor.batch.default.input]
  }
}

otelcol.processor.batch "default" {
  output {
    traces = [otelcol.exporter.otlphttp.rarecloud.input]
  }
}

otelcol.auth.basic "rarecloud" {
  username = "tempo"
  password = sys.env("TEMPO_PUSH_PASSWORD")
}

otelcol.exporter.otlphttp "rarecloud" {
  client {
    endpoint = "https://<your host>"
    auth     = otelcol.auth.basic.rarecloud.handler
  }
}
```

An app that runs in a Docker container on that server cannot reach the host's `127.0.0.1`, and a vps-apps server's firewall does not let containers reach the host's other addresses either (such as the Docker bridge's `172.17.0.1`): run the app with host networking (`network_mode: host`), so that its `127.0.0.1` is the host's.

Tempo keeps traces for 7 days and, like Loki, has no limit by size. It takes up to 250000 bytes of spans a second, about 200 spans of 1.2 KB, after a burst of 8 MB; a client that sends faster is refused (HTTP 429) and sends again later. A single request larger than the 8 MB burst is refused every time, however long the client waits: an SDK sends at most 512 spans in one request by default, and Alloy's batch block above at most `send_batch_max_size` spans (3000 by default in current Alloy), which you can set lower for large spans. To take more, set `TEMPO_INGESTION_RATE_BYTES` in `/opt/vps-apps-data/grafana/.env` and run `rc update`, after reading how Loki and Tempo share the disk, below. Tempo's own settings file, `/opt/vps-apps-data/grafana/config/tempo/tempo.yaml`, belongs to the installer: `rc update` writes it again, so a change you make there does not last. A server installed before Tempo gets it, its credential and the data source from `rc update`, which adds the Tempo login to `/root/vps-apps-credentials.txt` and keeps the Loki and admin logins there.

Loki and Tempo keep what they take on the server's own disk, the one Grafana's database, Prometheus and the system use too. Neither has a limit by size: what each keeps is bounded by its rate and how long it keeps it. Loki takes up to 0.25 MB a second, about 21 GB a day, and keeps 15 days; Tempo takes up to 250000 bytes a second, also about 21 GB a day, and keeps 7 days. Both store it compressed, but a sender stuck in a loop at both limits sends over 40 GB a day, far more than a 40 GB disk holds over 7 or 15 days. On a 40 GB server, where the system, the images and Prometheus's 4 GB leave about 30 GB, it fills the disk before anything expires: within a day when what it sends hardly compresses, in about a week when it compresses ten to one. A full disk stops Grafana's database and Prometheus too. Keep an eye on the disk on Grafana's home dashboard, and lower `LOKI_INGESTION_RATE_MB` or `TEMPO_INGESTION_RATE_BYTES` in `/opt/vps-apps-data/grafana/.env` (then run `rc update`) if your senders come near the limits.

Add more domains with `rc domain add <domain>`. Grafana and the two push addresses answer on every name, and the newest one becomes Grafana's main address, used in the links it writes.

Grafana runs from the newest release of Grafana 13, Loki from its `3` tag, Prometheus from `v3` and node-exporter from `v1`. `rc update` moves each to the newest release of the major version it runs, and never to another major version, because their database migrations only go forward. Tempo runs from the newest patch of Tempo 3.1, and `rc update` takes only Tempo 3.1's patches: Tempo's settings file comes with the installer's code, Tempo refuses to start on a setting it does not know, and its settings change between release lines. Tempo moves to a newer release line only with newer code that names it, when the server [moves to newer code](#move-a-server-to-newer-code). Back up the `vps-apps-grafana_grafana_data`, `vps-apps-grafana_loki_data`, `vps-apps-grafana_tempo_data` and `vps-apps-grafana_prometheus_data` volumes.

### openwebui

Open WebUI, a chat interface for AI models, on its built-in SQLite database. It needs about 2 GB of memory: once it has started, it uses about 1.1 GB on its own. It comes without a model of its own, and both of its connections, to an OpenAI-compatible API and to Ollama, start off until you set one up (below). The admin account (login: your `--admin-email`, or `admin@<your host>` without one, with your password) is the first account, made before Open WebUI is reachable from the internet, so nobody else can claim it. Sign-up is off, and an account you add or let sign up later waits as pending until you activate it. If your password is not 8 to 72 printable ASCII characters, a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

Once Open WebUI has started, it keeps sign-up, the default role for new accounts, the connections and its other settings in its own database, so you change them in the admin settings, not on the server. It sends no usage statistics.

To chat with a model from a provider (OpenAI, or any service with an OpenAI-compatible API), go to **Admin Panel** > **Settings** > **Connections**, turn on **OpenAI API**, open the connection, set the provider's address if it is not OpenAI, paste your API key and save.

To run models on this server instead, start Ollama next to Open WebUI, on its network, pull a model (see [the Ollama library](https://ollama.com/library)), then turn on **Ollama API** in the same page with the address `http://ollama:11434`:

```bash
docker run -d --name ollama --restart unless-stopped --network vps-apps-openwebui_default -v ollama:/root/.ollama ollama/ollama
docker exec ollama ollama pull <model>
```

Local models need at least 4 GB of memory and a 40 GB disk: the Ollama image takes about 8.5 GB and Open WebUI's about 6.5 GB, so a 25 GB disk has about 3 GB left for models. With the model's default context length, a small model can give an empty answer when you ask it about a file you uploaded: raise **Context Length** in the model's advanced parameters.

An account you add sees no models until you give it access: in **Admin Panel** > **Settings** > **Models**, open the model and change who can use it.

Open WebUI refuses sign-ins for an email address after 15 tries in 3 minutes. That slows guessing down, and it also means someone who knows your email address can keep you signed out for a few minutes at a time. We recommend two-factor login, which is there for every account at once: turn on **Require an authenticator for all users** in the **Authentication** page of the admin settings, and each account, yours included, sets up an authenticator app at its next sign-in (every device is signed out when you change it). The installer leaves it off, since it would ask for that setup before your first sign-in.

Add more domains with `rc domain add <domain>`. Open WebUI answers on every name, and the chat works on each. If you set up sign-in with another provider (OAuth), first set **WebUI URL** in **Admin Panel** > **Settings** > **General** to the address people use.

Open WebUI runs from the newest release line of Open WebUI 0 at install, for example `0.13`, which follows its newest patch release. `rc update` moves it to the newest release line of the same major version, and never to another major version, because its database migrations only go forward. Before it moves to another release line (not for a patch inside the line), `rc update` copies the database, consistently while Open WebUI runs, into the same volume as `vps-apps-backups/webui-<old line>.db` (on the server, `/var/lib/docker/volumes/vps-apps-openwebui_openwebui_data/_data/vps-apps-backups/`), keeping only the latest copy; when there is not enough free space for it or the copy fails, nothing changes. Open WebUI must be running for that move: if an earlier `rc update` did not finish, the next one applies the same release line again and keeps the copy it made, and if Open WebUI is stopped, `rc update` asks you to start it first. That copy together with the old image is the way back, and `rc update` prints both: stop Open WebUI, put the copy back as `webui.db` (and remove `webui.db-wal` and `webui.db-shm`), set the old `OPENWEBUI_IMAGE_REF` and `OPENWEBUI_IMAGE` in `/opt/vps-apps-data/openwebui/.env`, and start it. The copy covers the database only: users, chats and settings. Uploaded files and the knowledge index stay in the volume as the newer release left them, so after going back you may need to index your knowledge files again. For a full way back, take a snapshot of the server or back up the whole volume before `rc update`. Back up the `vps-apps-openwebui_openwebui_data` volume: it holds the database, the uploaded files and your connection keys.

#### Store documents in Qdrant

Open WebUI keeps the vectors of the files you upload and of your knowledge bases in its built-in database, in its volume. To keep them in a Qdrant instead, for example a server running our [qdrant](#qdrant) app, give `rc vectordb` the Qdrant's address and its API key, here from a file:

```bash
rc vectordb qdrant https://<qdrant host> < key-file
```

Without a file, `rc vectordb qdrant https://<qdrant host>` asks for the key and does not show what you type. The key never goes on the command line. `rc vectordb` first checks that the Qdrant answers with that key, and changes nothing when it cannot connect, the key is refused or the address is not a Qdrant. Then it saves the address and the key in `/opt/vps-apps-data/openwebui/.env`, which only root can read, starts Open WebUI again with them and waits until it answers; if Open WebUI does not start with them, the previous setting is put back. Give it an access token with manage access, made on the **Access Tokens** page of the Qdrant dashboard, rather than the API key itself: the API key also signs every token, so replacing it stops every other app and token that uses that Qdrant. Open WebUI creates its own collections, named `open-webui_...`, so `rc vectordb` refuses a read-only token or one limited to some collections. Use one Qdrant per Open WebUI server, and never share it with another: **Reset** in **Admin Panel** > **Settings** > **Documents** deletes every collection on that Qdrant whose name starts with `open-webui`. The address is reached over HTTPS on port 443 unless you add another port to it, and gRPC is not used.

`rc vectordb` alone says which database is in use, and `rc vectordb chroma` goes back to the built-in one. Vectors are not copied either way: index the documents you added before again with **Reindex** in **Admin Panel** > **Settings** > **Documents**, or upload them again.

### qdrant

Qdrant, the vector database, with its REST API and its web dashboard at `https://<your host>/dashboard`. Qdrant has no user accounts: its API key opens everything, and the key is in force before Qdrant is reachable from the internet. The key is always generated on the server, 64 random hex characters. The password you set when you ordered the server is never the key: an API key ends up in client configs and signs access tokens, and the server's root password must not travel with it. Send the key in the `api-key` header, or paste it when the dashboard asks for it.

The key is on the [server page](#the-server-page) at `https://<your host>/_server/`, behind a login with the server's root password: it shows the REST address, the key with a copy button, short examples for curl, Python (`qdrant-client`) and JavaScript (`@qdrant/js-client-rest`) that read the key from the `QDRANT_API_KEY` environment variable, and a link to the dashboard. Opening `https://<your host>/` in a browser takes you there (a browser says it is opening a page; one too old to say so gets Qdrant's answer, and `/_server/` works all the same); an API client asking `/` for Qdrant's version gets Qdrant's answer as before, whatever its `Accept` header, and every other path is Qdrant's own. The key is also in `/root/vps-apps-credentials.txt`, which only root can read, for SSH (`cat /root/vps-apps-credentials.txt`).

The server page and Qdrant's dashboard share one address, `https://<your host>`, so the browser treats them as one site. The page keeps other sites from opening it in a window they control or loading it, but a script running on that address could still open the login page or draw a fake one there, for example through a flaw in the dashboard, which shows data stored in Qdrant. So type the root password only on a page you opened yourself at `https://<your host>/_server/`, never on one a link or the dashboard opened for you.

**Make a new API key** on the page replaces the key: the server writes a new one into Qdrant's settings, the credentials file and the page, restarts Qdrant and proves that the new key opens it and the old one no longer does; if Qdrant does not take the new key, it keeps the old one and the page says so. Every app that uses the old key, and every access token made with it, stops working until you give it the new one.

Qdrant can only check the key against the key itself, not against a hash, so the key is in Qdrant's settings file on the server, `/opt/vps-apps-data/qdrant/config/vps-apps.yaml`, which only root can read, and in the copy the page shows, `/opt/vps-apps-data/qdrant/page-key/api-key`, which only root and the page can read. It is in no other file, container setting or log.

Access tokens (Qdrant's JWT RBAC) are on. Instead of giving your apps the key, give each one a token signed with the key that allows reading or writing only the collections it needs. The dashboard makes them on its **Access Tokens** page; see [Granular Access API Keys](https://qdrant.tech/documentation/security/#granular-access-api-keys). A new key makes every token invalid.

Qdrant keeps the vectors in memory by default, so the memory it needs grows with your data: plan the server's memory for the size of your collections. Clients use the REST API on port 443. Give them the port with the address, since the clients default to 6333: in Python, `QdrantClient(url="https://<your host>:443", api_key=...)`, and in JavaScript, `new QdrantClient({url: 'https://<your host>', port: 443, apiKey: ...})`. gRPC is not served, so leave `prefer_grpc` off. Qdrant sends no usage statistics.

Add more domains with `rc domain add <domain>`: Qdrant and the server page answer on every name.

Qdrant runs from its newest release line at install, for example `v1.20`, which follows its newest patch release. Qdrant must not skip a release line when it upgrades, so `rc update` takes one step at a time: first the newest patch of its line, then the next line, and it says which. It moves to the next line only when Qdrant itself answers that it runs the current one and is ready, and its container runs the image the `.env` names; when Qdrant does not answer, or still runs an older line or an older image because an earlier update did not finish, it applies the current line again and says so. When Qdrant runs a newer line than the `.env` names, or more than one line behind it, `rc update` changes nothing and fails. After each step, wait until Qdrant answers before running `rc update` again, until it no longer says that Qdrant moves. It never moves to another major version. Back up the `vps-apps-qdrant_qdrant_storage` volume, and `vps-apps-qdrant_qdrant_snapshots`, where the snapshots you ask Qdrant for are written.

### postgresql

PostgreSQL 18 with pgvector, for vector search, open to your apps on port 5432 over TLS. It comes with one database, `app`, and one account, `admin`, which owns `app` and can create more databases and accounts. pgvector is already enabled in `app`. `admin` is not a superuser, so a leaked password reaches your data but not the server itself. The superuser, `postgres`, logs in only on the server: over SSH, `rc psql` opens psql as `postgres`, for the few things `admin` cannot do.

The password of `admin` is always generated on the server, 64 random hex characters. The password you set when you ordered the server is never the database password. It is on the [server page](#the-server-page) at `https://<your host>/_server/`, behind a login with the server's root password (opening `https://<your host>/` takes you there): the host, the port, the database, the user, the password (hidden until you show it), a connection string, and short examples for `psql`, Python (`psycopg`) and Node.js (`pg`) that read the password from the `PGPASSWORD` environment variable. The same details are in `/root/vps-apps-credentials.txt`, which only root can read, for SSH (`cat /root/vps-apps-credentials.txt`).

Every network connection uses TLS (`rc psql` on the server goes through PostgreSQL's local socket, not the network). A connection without it is refused before PostgreSQL asks for a password, and TLS 1.2 is the oldest version it takes. The certificate is the one the proxy gets for the server's own name from a public certificate authority, so your clients check it with the CA certificates their system already has, with no file from you. Connect with `sslmode=verify-full`, which checks the certificate and the name. The certificate renews by itself: twice a day, and two minutes after every reboot, the server gives PostgreSQL the newest one the proxy holds, and PostgreSQL loads it without a restart, so open connections keep their session. `rc status` shows when the certificate expires, and warns when that is less than 14 days away, which most often means the server's name no longer points at the server.

- **psql, Python (`psycopg`) and other clients built on libpq:** `postgresql://admin@<your host>:5432/app?sslmode=verify-full&sslrootcert=system`, with the password in `PGPASSWORD`. `sslrootcert=system` needs libpq 16 or newer. With an older client, or one built without the system's certificates, point `sslrootcert` at the system's CA bundle file instead, such as `/etc/ssl/certs/ca-certificates.crt` on Debian and Ubuntu.
- **Node.js (`pg`):** give it the host, port, database and user with `ssl: { rejectUnauthorized: true }`, as the page's example does; Node's own CA certificates cover the server's. Do not hand `pg` the connection string above: it reads `sslrootcert` as the name of a file.

Apps on the same server connect like any other client, to the server's name over TLS, whether they run in a container on their own Docker network or on the host itself; a connection to `localhost` without TLS is refused.

`admin` can make an account for each of your apps, a read-only one for reports, for example: they log in over TLS with their password, as `admin` does. In a database `admin` creates, enable pgvector over SSH with `rc psql -d <database> -c 'CREATE EXTENSION vector'`; `vector` is not a trusted extension, so `admin` cannot enable it itself.

**Make a new password** on the page replaces the password of `admin`: the server makes a new one, puts it in force, and proves that it opens `app` over TLS and that the old one no longer does; if it cannot prove that, `admin` keeps the old one and the page says so. Apps that are connected keep their session; every new connection needs the new password. If you change the password of `admin` yourself (`ALTER ROLE` or psql's `\password`), the server leaves it as it is: the page and the credentials file keep showing the old one, and after the next reboot the page says that it no longer opens the database. Make a new password on the page to get back to one the page shows.

The installer opens port 5432 in the firewall to every address, over IPv4 and IPv6, so anyone on the internet can reach PostgreSQL's TLS handshake and try a password. When no client outside the server needs it, close the port with `rc port close 5432`; `rc port open 5432` opens it again, and `rc update` leaves your choice as it is. The firewall opens a port to everyone or to no one: it cannot let in only some addresses.

The connection rules, `/opt/vps-apps-data/postgresql/hba/pg_hba.conf`, belong to the app, and `rc update` writes them again, so a change made there does not last. They let every account but `postgres` log in over TLS with its password, from any address.

PostgreSQL's memory settings come from the server's memory at install: a quarter of it for `shared_buffers`, three quarters for `effective_cache_size`.

Back up with `pg_dump`. On the server, as root, this writes a dump of everything in `app`, made as `postgres`:

```bash
cd /opt/vps-apps/current/apps/postgresql
docker compose -f compose.yml -f compose.expose.yml --env-file /opt/vps-apps-data/postgresql/.env exec -T -u postgres postgres pg_dump -Fc app > /root/app.dump
```

From another machine, over TLS, `pg_dump -Fc -f app.dump "postgresql://admin@<your host>:5432/app?sslmode=verify-full&sslrootcert=system"`, with the password in `PGPASSWORD`, dumps what `admin` can read. Use `pg_dump` 18 or newer: an older one refuses a newer server. Restore into a database `admin` owns with `pg_restore --no-owner`, so the objects belong to the account that restores them. The data itself is in the `vps-apps-postgresql_postgres_data` volume; a copy of it is consistent only while PostgreSQL is stopped, or as part of a snapshot of the whole server.

Add more domains with `rc domain add <domain>`: the server page answers on every name. PostgreSQL keeps the certificate of the server's own name, so clients connect with that name, the one the page shows.

PostgreSQL runs from pgvector's `pg18-trixie` image: PostgreSQL 18 on Debian 13. `rc update` moves it to the newest build of that image, and never to another PostgreSQL major or Debian release: if the tag ever points at one, `rc update` changes nothing and says why. When a newer build brings a newer pgvector, `rc psql -d app -c 'ALTER EXTENSION vector UPDATE'` after `rc update` gives `app` its new functions (do the same in each database where you enabled it); the ones you use keep working without it. A new major cannot open the data without an upgrade, and a new Debian release can change how text sorts in indexes that use the system's collations. Moving to a new major is not automatic. The simple way is a dump with `pg_dump` and a restore with `pg_restore` on a new server that runs the new major.

### mariadb

MariaDB 12.3, the long-term support release, open to your apps on port 3306 over TLS. It comes with one database, `app`, and one account, `admin`, which has every right on `app` and on every database it creates, and can give its rights on `app` to other accounts. `admin` has no right on the server as a whole and none on MariaDB's own databases (`mysql`, `sys` and `performance_schema`), so a leaked password reaches your data but not the server itself. That is also why `admin` cannot create accounts: in MariaDB, the right to create accounts is also the right to change or drop any account, `root` included. `root` logs in only on the server, over MariaDB's local socket: over SSH, `rc mariadb` opens the MariaDB client as `root`, for what `admin` cannot do: making another account with `CREATE USER`, or giving an account rights on another database than `app` with `GRANT`. `admin` can give an account rights on `app`; it cannot pass on its rights to other databases, because an account given rights through `admin`'s wildcard would also reach MariaDB's own databases. Give a new account the host `'%'` or a client's IP address, such as `CREATE USER 'reports'@'%'`, not `localhost` or a host name: MariaDB matches a network connection by its IP address alone, so such an account would never log in from another machine.

The password of `admin` is always generated on the server, 64 random hex characters. The password you set when you ordered the server is never the database password. It is on the [server page](#the-server-page) at `https://<your host>/_server/`, behind a login with the server's root password (opening `https://<your host>/` takes you there): the host, the port, the database, the user, the password (hidden until you show it), a connection string, and short examples for the `mariadb` and `mysql` clients, Python (PyMySQL) and Node.js (`mysql2`) that read the password from the `MYSQL_PWD` environment variable. The same details are in `/root/vps-apps-credentials.txt`, which only root can read, for SSH (`cat /root/vps-apps-credentials.txt`).

Every network connection uses TLS (`rc mariadb` on the server goes through MariaDB's local socket, not the network). A connection without it is refused with error 3159 (`Connections using insecure transport are prohibited`) whatever its user and password, and TLS 1.2 is the oldest version it takes. In the MySQL protocol the client sends its user name and a one-time scramble of its password (never the password itself) in its first message, before the server can refuse it; a client set up without TLS sends those once, in the clear, and gets the refusal. The certificate is the one the proxy gets for the server's own name from a public certificate authority, so your clients check it with the CA certificates their system already has, with no file from you. Ask your client to verify the certificate and its name:

- **`mariadb` client:** `--ssl-verify-server-cert --ssl-ca=/etc/ssl/certs/ca-certificates.crt` (the system's CA bundle on Debian and Ubuntu; elsewhere, your system's file). Give `--ssl-ca`: without it, a client of MariaDB 11.4 or newer may accept a certificate it cannot verify, by checking it against the password instead.
- **`mysql` client, 8.0 or newer:** `--ssl-mode=VERIFY_IDENTITY --ssl-ca=/etc/ssl/certs/ca-certificates.crt`. On Debian, `mysql` is MariaDB's client, which takes the `mariadb` options above. `admin` logs in with `mysql_native_password`, which a MySQL 9 client may need to load as a plugin.
- **Python (PyMySQL):** `ssl=ssl.create_default_context()`; PyMySQL verifies nothing when it gets no CA or context.
- **SQLAlchemy, with PyMySQL:** `connect_args={"ssl": ssl.create_default_context()}` in `create_engine`.
- **Node.js (`mysql2`):** `ssl: { rejectUnauthorized: true, verifyIdentity: true }`; without `verifyIdentity`, `mysql2` does not check the name.

The connection string on the page ends in `?ssl-mode=VERIFY_IDENTITY`. Not every tool reads that from a URL: `mysql2`, PyMySQL and SQLAlchemy ignore it, so set TLS for them in code, as above.

The certificate renews by itself: twice a day, and two minutes after every reboot, the server gives MariaDB the newest one the proxy holds, and MariaDB loads it with `FLUSH SSL`, without a restart, so open connections keep their session. `rc status` shows when the certificate expires, and warns when that is less than 14 days away, which most often means the server's name no longer points at the server.

Apps on the same server connect like any other client, to the server's name over TLS, whether they run in a container on their own Docker network or on the host itself.

**Make a new password** on the page replaces the password of `admin`: the server makes a new one, puts it in force, and proves that it opens `app` over TLS and that the old one no longer does; if it cannot prove that, `admin` keeps the old one and the page says so. Apps that are connected keep their session; every new connection needs the new password. If you change the password of `admin` yourself (`SET PASSWORD` or `ALTER USER` from a client), the server leaves it as it is: the page and the credentials file keep showing the old one, and after the next reboot the page says that it no longer opens the database. Make a new password on the page to get back to one the page shows.

The installer opens port 3306 in the firewall to every address, over IPv4 and IPv6, so anyone on the internet can reach MariaDB's TLS handshake and try a password. When no client outside the server needs it, close the port with `rc port close 3306`; `rc port open 3306` opens it again, and `rc update` leaves your choice as it is. The firewall opens a port to everyone or to no one: it cannot let in only some addresses.

MariaDB's memory comes from the server's memory at install: half of it for the InnoDB buffer pool (`innodb_buffer_pool_size`), where InnoDB keeps its data and indexes.

Back up with `mariadb-dump`. On the server, as root, this writes a dump of `app`, made as `root`:

```bash
cd /opt/vps-apps/current/apps/mariadb
docker compose -f compose.yml -f compose.expose.yml --env-file /opt/vps-apps-data/mariadb/.env exec -T mariadb mariadb-dump --no-defaults --protocol=socket --skip-ssl -u root --single-transaction --routines --events --databases app > /root/app.sql
```

`--skip-ssl` turns TLS off on MariaDB's local socket alone, which never leaves the container; with TLS asked for there, the client would fail once the certificate has expired. `rc mariadb` does the same.

From another machine, over TLS, `mariadb-dump --host=<your host> --user=admin --ssl-verify-server-cert --ssl-ca=/etc/ssl/certs/ca-certificates.crt --single-transaction --routines --events --databases app > app.sql`, with the password in `MYSQL_PWD`, dumps what `admin` can read. Restore with the `mariadb` client and the same TLS options: `mariadb ... < app.sql`. The data itself is in the `vps-apps-mariadb_mariadb_data` volume; a copy of it is consistent only while MariaDB is stopped, or as part of a snapshot of the whole server.

Add more domains with `rc domain add <domain>`: the server page answers on every name. MariaDB keeps the certificate of the server's own name, so clients connect with that name, the one the page shows.

MariaDB runs from the official `mariadb:12.3` image: MariaDB 12.3 on Ubuntu 24.04. `rc update` moves it to the newest build of 12.3, and never to another release line: if the tag ever points at one, `rc update` changes nothing and says why. A new release line can change the data files and MariaDB's own tables, and MariaDB documents the move as an upgrade of its own, with a backup first. Moving to a new release line is not automatic. The simple way is a dump with `mariadb-dump` and a restore on a new server that runs the new release.

### valkey

Valkey 9, the open-source key-value store that speaks the Redis protocol, open to your apps on port 6379 over TLS only. Use it for job queues (BullMQ, Laravel Horizon, Sidekiq, Celery), a cache, sessions, rate limits, and the short-term memory of AI agents. A server with 1 vCPU, 1 GB of memory and 25 GB of disk is enough to start.

It comes with one account, `app`, whose password is always generated on the server, 64 random hex characters. The password you set when you ordered the server is never Valkey's password. It is on the [server page](#the-server-page) at `https://<your host>/_server/`, behind a login with the server's root password (opening `https://<your host>/` takes you there): the host, the port, the user, the password (hidden until you show it), a `rediss://` URL, and short examples for `valkey-cli` and `redis-cli`, Node.js (ioredis and BullMQ), Python (redis-py) and Laravel, which read the password from the `VALKEY_PASSWORD` environment variable. The same details are in `/root/vps-apps-credentials.txt`, which only root can read, for SSH.

Log in with the user name `app` and its password: in a URL, `rediss://app:<password>@<your host>:6379`; in a client, the options `username` and `password`. Valkey's default user is off, so a client that sends only a password (`AUTH <password>`, without a user name) is refused, and so is one that does not log in at all: it can run nothing, not even `PING`.

`app` can run every command except the ones that would let it take the server over or break it, which it is refused with `NOPERM`:

- `CONFIG SET` and `CONFIG REWRITE`: they change Valkey's own settings, such as where it writes its files. `CONFIG GET` works.
- every `ACL` subcommand but `ACL WHOAMI`: they make or change accounts, `app` itself included.
- `MODULE` and `DEBUG`: they load code into Valkey or crash it on purpose. Valkey also refuses them to everyone, as it does changes to its protected settings.
- `SHUTDOWN`, `FAILOVER`, `REPLICAOF` and `SLAVEOF`: they stop Valkey or make it copy another server, dropping your data.
- `SYNC`, `PSYNC`, `REPLCONF` and `MIGRATE`: replication and the move of keys to another server.
- `PFDEBUG` and `PFSELFTEST`: internal tests.
- `SCRIPT DEBUG`: the Lua debugger, which can stop the whole server while you step through a script. `SCRIPT LOAD`, `EXISTS`, `FLUSH` and `KILL` work.
- `CLIENT PAUSE` and `CLIENT UNPAUSE`: they stop every other client. The rest of `CLIENT` works.

Lua scripts (`EVAL`, `EVALSHA`, `FUNCTION`), transactions, streams, pub/sub, `CLIENT SETNAME` and `CLIENT LIST`, `INFO` and `MONITOR` all work, which is what BullMQ, Horizon and session stores use.

Every network connection uses TLS, version 1.2 or newer. A connection without it is closed by Valkey before anything is read. The certificate is the one the proxy gets for the server's own name from a public certificate authority, so your clients check it with the CA certificates their system already has, with no file from you. Ask your client to verify the certificate:

- **`valkey-cli` and `redis-cli`:** `--tls --cacert /etc/ssl/certs/ca-certificates.crt --user app`, with the password in `REDISCLI_AUTH`. They check that a public authority issued the certificate, not that it is for the name you gave.
- **ioredis and BullMQ (Node.js):** `tls: { servername: '<your host>' }`; Node checks the certificate and its name. BullMQ's workers also need `maxRetriesPerRequest: null`.
- **redis-py:** `ssl=True, ssl_check_hostname=True`, or a `rediss://` URL.
- **Laravel, with phpredis:** `REDIS_URL=tls://app:${VALKEY_PASSWORD}@<your host>:6379`, with the password after `VALKEY_PASSWORD=` in your `.env`.

The certificate renews by itself: twice a day, and two minutes after every reboot, the server gives Valkey the newest one the proxy holds, and Valkey reads it again by itself within five minutes, without a restart, so open connections keep their session. `rc status` shows when the certificate expires, and warns when that is less than 14 days away.

Over SSH, `rc valkey` opens `valkey-cli` on the server, logged in as `app` through Valkey's local socket, and `rc valkey <command>` runs one command, such as `rc valkey INFO memory`.

**Make a new password** on the page replaces the password of `app`: the server makes a new one, puts it in force, and then shows it, since the page always shows the password Valkey takes. It also proves over TLS that the new one logs in and the old one no longer does, and the page says so when that check does not pass. If Valkey does not take the new password, `app` keeps the old one and the page says so. Apps that are connected keep their session; every new connection needs the new password. The accounts are in `/opt/vps-apps-data/valkey/conf/users.acl`. `rc update` rewrites that file with the newest rules for `app` and has Valkey load it. It keeps a password you set there by hand as a hash (`#` and its 64 hex SHA-256 digits, anywhere on the `user app` line); a password written in clear text (`>password`) is replaced by the one the page shows. When Valkey then refuses the page's password, the page says that the password it shows no longer works, until you make a new one.

**Memory.** Valkey may use half of the server's memory less 128 MB (at least 64 MB), set at install: about 350 MB on a 1 GB server, 870 MB on 2 GB, 1.9 GB on 4 GB. The rest is for the system and for the copy Valkey makes of itself when it saves, which can need as much memory again while your apps write. By default the eviction policy is `noeviction`: Valkey never drops a key to make room, and once the limit is reached a write is refused until keys expire or are deleted. That is what a queue needs, so no job is lost: BullMQ and Laravel Horizon expect it. For a pure cache, `rc valkey policy allkeys-lru` lets Valkey drop the least recently used keys instead; `rc valkey policy` shows the policy in force and `rc valkey policy noeviction` goes back. Valkey restarts for a few seconds and keeps its data.

**Persistence.** Valkey writes every change to its append-only file and syncs it to disk every second, and also saves a snapshot (RDB) every hour, every 5 minutes after 100 changes and every minute after 10,000. A crash loses at most about a second of writes. Both are in the `vps-apps-valkey_valkey_data` volume.

The installer opens port 6379 in the firewall to every address, over IPv4 and IPv6, so anyone on the internet can reach Valkey's TLS handshake and try a password. When no client outside the server needs it, close the port with `rc port close 6379`; `rc port open 6379` opens it again, and `rc update` leaves your choice as it is.

Back up with a snapshot: on the server, `rc valkey BGSAVE` writes one, and the files in the `vps-apps-valkey_valkey_data` volume (`dump.rdb` and the `appendonlydir` directory) are a consistent copy once it has finished (`rc valkey LASTSAVE` changes). `valkey-cli --rdb`, which copies a snapshot over the network, needs `SYNC`, which `app` is refused.

Add more domains with `rc domain add <domain>`: the server page answers on every name. Valkey keeps the certificate of the server's own name, so clients connect with that name, the one the page shows.

Valkey runs from the official `valkey/valkey:9` image. `rc update` moves it to the newest build of Valkey 9, and never to another major version: if the tag ever points at one, `rc update` changes nothing and says why, since a new major version can change the format of the data files. Moving to it is an upgrade of its own, with a backup first.

### nodejs

A Node.js server for your own app, run the way Node.js apps are run everywhere: your code in a folder, PM2 keeping it running and starting it again after a reboot, and `git pull` to update. Node.js comes from NodeSource's signed apt repository on the current LTS line, Node.js 26. The proxy serves your app over HTTPS on the server's name and on every domain you add. A server with 1 vCPU, 1 GB of memory and 25 GB of disk is enough to start.

Your app runs as the user `node`, from `/home/node/app`. Your app must listen on PORT (3000) on all interfaces (0.0.0.0), not only on 127.0.0.1, because the proxy reaches it from its container: read the port from `process.env.PORT`, and with Fastify, for example, `listen({ port: process.env.PORT, host: '0.0.0.0' })`. PM2 runs it with `~/ecosystem.config.cjs`, which starts `npm start` in `~/app`, so any app whose `package.json` has a `start` script deploys as it is; the file is yours, for your own environment variables. `node` has no password and no sudo. Root's SSH keys are kept in a marked block of `~node/.ssh/authorized_keys`, updated each time root's `/root/.ssh/authorized_keys` changes, so `ssh node@<your host>` works with every key root logs in with, a key you add later included, and root can `su - node`. Add keys of your own outside that block: they stay as they are. To stop the sync, run `systemctl mask --now vps-apps-node-keys.path` as root: the block then stays as it is, and `rc update` leaves it alone. Until you deploy, a starter app answers on your name with this guide. As `node`, the first deploy:

```sh
cd && rm -rf ~/app && git clone <your repository> ~/app && cd ~/app && npm ci && npm run build --if-present && pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save
```

`pm2 save` keeps the list of apps for the next boot. Then every update is:

```sh
cd ~/app && git pull && npm ci && npm run build --if-present && pm2 reload ~/ecosystem.config.cjs --update-env && pm2 save
```

`pm2 reload` restarts your app on the new code, so it is away for a second or so while it starts again. For a private repository, run `ssh-keygen -t ed25519` as `node` and add `~/.ssh/id_ed25519.pub` to the repository as a read-only deploy key. `pm2 logs` follows your app's output, as does `rc logs` for root; the files are in `/home/node/.pm2/logs`, turned over daily (seven days kept). An npm package that compiles native code needs build tools: `apt install build-essential` as root.

Port 3000 is never open to the internet: the firewall lets in only the proxy's Docker network, on that network's own bridge, and the install checks it before it says ready. `rc port open 3000` is refused, as it would serve your app over plain HTTP. `rc domain add <domain>` serves your app on one more name, with a certificate of its own. Open another port your app listens on with `rc port open` only when it must be reached from outside.

PM2 runs only as `node`, from its systemd unit `pm2-node.service`, with its daily version check, which reports the server to PM2's makers, turned off. A PM2 that `node` started itself, outside the unit, keeps running: `rc status` says so, and `rc restart` or `rc update` moves it into the unit, with its list saved first. `rc status` and `rc logs` only read, and never stop or start PM2. `rc status` shows the Node.js and PM2 versions and PM2's list, and says when your app does not answer on port 3000, `rc restart` reloads every app PM2 runs, and `rc update` moves Node.js to the newest release of its major version and PM2 to the version this code pins, restarting PM2 on them when one changed (with the app list saved first). It never touches `/home/node/app` or `~/ecosystem.config.cjs`. The automatic security updates cover Ubuntu's own packages, so Node.js updates come with `rc update`. The server stays on the major version it was installed with: a new major version is a move of its own, as it can change how your app runs.

### python

A Python server for your own app (FastAPI, Flask, Django, or anything else that serves HTTP), run the way Python apps are run in production: your code in a folder, its dependencies in a virtual environment made by [uv](https://docs.astral.sh/uv/), systemd keeping it running and starting it again after a reboot, and `git pull` to update. Python itself is managed by uv for your app, on the current stable line, Python 3.15; Ubuntu's own `python3` is left as it is, and uv never uses it (`/etc/uv/uv.toml` sets `python-preference = "only-managed"`), so a repository pinned to another line, 3.12 say, gets uv's own build of it, with the headers native packages compile against. The proxy serves your app over HTTPS on the server's name and on every domain you add. A server with 1 vCPU, 1 GB of memory and 25 GB of disk is enough to start.

Your app runs as the user `python`, from `/home/python/app`, as the systemd service `app`. Your app must listen on PORT (8000) on all interfaces (0.0.0.0), not only on 127.0.0.1, because the proxy reaches it from its container. Through the proxy, your app sees https and the visitor's IP address: the proxy sends them in `X-Forwarded-Proto` and `X-Forwarded-For`, and `~/start.sh` lets uvicorn trust them. The service starts it with `~/start.sh`, which runs `uvicorn main:app` from `~/app/.venv`; the file is yours, so put your own command there (it carries the gunicorn line for Django and Flask) and your environment variables. `python` has no password and no sudo. Root's SSH keys are kept in a marked block of `~python/.ssh/authorized_keys`, updated each time root's `/root/.ssh/authorized_keys` changes, so `ssh python@<your host>` works with every key root logs in with, a key you add later included, and root can `su - python`. Add keys of your own outside that block: they stay as they are. To stop the sync, run `systemctl mask --now vps-apps-python-keys.path` as root: the block then stays as it is, and `rc update` leaves it alone. Until you deploy, a starter app (FastAPI and Uvicorn) answers on your name with this guide. As `python`, the first deploy:

```sh
cd && rm -rf ~/app && git clone <your repository> ~/app && cd ~/app && uv sync --frozen
```

A repository with a `requirements.txt` instead of `uv.lock` uses `uv venv --allow-existing && uv pip install -r requirements.txt` in place of `uv sync --frozen`. Change `~/start.sh` if your app starts another way, then start it with `systemctl restart app`. Every update is:

```sh
cd ~/app && git pull && uv sync --frozen && systemctl restart app
```

With a `requirements.txt`, an update is:

```sh
cd ~/app && git pull && uv pip install -r requirements.txt && systemctl restart app
```

`systemctl restart app` stops your app and starts it on the new code, so it is away while it starts again. `python` may start, stop and restart its own service, and no other, without sudo (a polkit rule in `/etc/polkit-1/rules.d/50-vps-apps-python.rules`). For a private repository, run `ssh-keygen -t ed25519` as `python` and add `~/.ssh/id_ed25519.pub` to the repository as a read-only deploy key. `journalctl -u app -f` follows your app's output as `python`, as does `rc logs` for root. A package that compiles native code needs build tools: `apt install build-essential` as root.

The service is locked down: it runs as `python` with no way to gain privileges, sees the whole file system read-only except `/home/python` (and a `/tmp` of its own), does not see the other homes or `/root`, and leaves no core dumps. If your app crashes, systemd starts it again two seconds later. Settings of your own for the service go in a drop-in, `systemctl edit app` as root, which `rc update` leaves alone.

Port 8000 is never open to the internet: the firewall lets in only the proxy's Docker network, on that network's own bridge, and the install checks it before it says ready. `rc port open 8000` is refused, as it would serve your app over plain HTTP. `rc domain add <domain>` serves your app on one more name, with a certificate of its own.

uv comes from Astral's release on GitHub, at a version this code pins and checked against the checksum pinned beside it. `rc status` shows the Python of your app's `.venv`, uv's version and the service's state, `rc restart` restarts the service, and `rc update` moves uv to the version this code pins. It never touches `/home/python`: not your app, its `.venv`, `~/start.sh` or the Pythons uv installed. The automatic security updates cover Ubuntu's own packages, not the Python uv installed, so to move it to the newest release of its line, run this as `python`; the `.venv` and `rc status` follow it:

```sh
uv python upgrade 3.15 && cd ~/app && uv sync --frozen && systemctl restart app
```

### ghrunner

A GitHub Actions self-hosted runner. The runner is GitHub's own `actions/runner`, from its newest release, checked against the SHA-256 GitHub publishes for it, and runs on the server itself as the user `ghrunner`, which can use the server's Docker. Jobs that use `container:` and `services:` work as GitHub documents them.

An order cannot carry a GitHub token, so the runner is installed unregistered, and you register it from the page at `https://<your host>/`. It is a [server page](#the-server-page): it shows nothing before a login with the server's root password. On the page, paste your repository or organization address and the registration token from GitHub (your repository's **Settings** > **Actions** > **Runners** > **New self-hosted runner**, the value after `--token`; it is valid for one hour). The server registers the runner and starts it, and the page shows the outcome. In your workflows, use `runs-on: self-hosted`.

The runner stays registered between jobs. Registering again from the page replaces it; when the new registration fails, the earlier one stays in place.

Jobs run as `ghrunner` and can use Docker, which gives them full control of the server, and files one job leaves behind are there for the next. Register the runner only with repositories whose workflows you trust. GitHub advises against self-hosted runners on public repositories, where a pull request from a fork could run code on the server.

The runner updates itself, as GitHub requires. `rc update` refreshes the page only. `rc logs` shows the page; the runner's own log is `journalctl -u vps-apps-ghrunner`, and each registration's is `journalctl -u vps-apps-ghrunner-register`. Add more domains with `rc domain add <domain>`: the page answers on every name, behind the same login. A runner server installed when the page asked for the user `admin` moves to the root password with `rc update`.

### glrunner

GitLab Runner with the Docker executor, from GitLab's official image. Every job runs in its own container (`ubuntu:24.04` when your `.gitlab-ci.yml` names no image), and jobs can use the server's Docker, so they can build and run images. Jobs run side by side: one for every 2 GB of memory, at most one per CPU.

An order cannot carry a GitLab token, so the runner is installed unregistered, and you register it from the page at `https://<your host>/`. It is a [server page](#the-server-page): it shows nothing before a login with the server's root password. In GitLab, create a runner (your project's **Settings** > **CI/CD** > **Runners** > **Create project runner**) and copy its runner authentication token, which starts with `glrt-`. On the page, paste your GitLab address (`https://gitlab.com` for GitLab.com, or your own GitLab) and the token. The server registers the runner, and the page shows the outcome. Registration tokens, which GitLab no longer uses by default, are not accepted.

Registering again from the page replaces this server's runner; when the new registration fails, the runner keeps the one it had.

Jobs can use Docker, which gives them full control of the server. Register the runner only with projects whose pipelines you trust.

GitLab Runner runs from the newest release at install, pinned to that version. `rc update` moves it to the newest release of the same major version, never to the next one, whose changed defaults need a look first. `rc logs gitlab-runner` shows the runner's log, and each registration's is `journalctl -u vps-apps-glrunner-register`. Add more domains with `rc domain add <domain>`: the page answers on every name, behind the same login. A runner server installed when the page asked for the user `admin` moves to the root password with `rc update`. Back up the `vps-apps-glrunner_gitlab_runner_config` volume, which holds the runner's registration.

### coolify

Coolify 4, a self-hosted platform that builds and runs your apps, databases and services from a Git repository, a Dockerfile, a Compose file or an image, with HTTPS for each. It is installed with Coolify's own installer, the one of the release 4.7.10, checked against that release's SHA-256 before it runs. The installer sets up the version Coolify's stable channel names that day, never one older than 4.7.10. Only the installer is checked that way: the files it then downloads (Coolify's Compose files, its settings template and its upgrade script, from Coolify's CDN) and the images they name (from Docker Hub and GitHub's registry) come as Coolify publishes them, the same way Coolify's own daily update fetches them.

Your login is your `--admin-email` and your password. The account is created before the dashboard is reachable from the internet, and sign-up is turned off, so nobody else can claim the server; the install does not finish until a login with your password works and a sign-up is refused. Coolify's rule for the password is at least 8 characters, with lowercase and capital letters, a digit and a symbol, and not one found in a known data breach. If yours does not meet it, a strong one is generated and saved to `/root/vps-apps-credentials.txt`.

Coolify brings its own proxy, Traefik, which takes ports 80 and 443 at the end of the install, and serves the dashboard at `https://<your host>` with a Let's Encrypt certificate (Traefik requests it without an account email). Coolify's own ports, 8000 for the dashboard and 6001 and 6002 for its realtime service, and Traefik's 8080 stay closed to the outside: do not open 8000 with `rc port`, since it serves the dashboard without HTTPS. The apps you deploy are reached through Traefik on 80 and 443. A database you make public in Coolify publishes a port, which stays closed until you open it with `rc port open <port>`.

Give each app its domain in Coolify: point the domain's A record at the server, then set it on the app's page in the dashboard. The dashboard's own domain is under **Settings**. `rc domain add` refuses on a Coolify server, since Coolify's proxy, not the installer's, serves every name.

Coolify manages the server it runs on over SSH, as root: its installer adds its own key to `/root/.ssh/authorized_keys`, and Coolify connects from its container to the server's port 22. The install limits that key to loopback and private addresses, the ones Coolify's containers connect from, with no forwarding, so a copy of it cannot log in from the internet; `rc update` limits it again if Coolify's installer added it anew. Your own keys stay as they are, one whose comment is `coolify` too (Coolify's installer deletes such lines; the install puts them back), and your SSH login stays as the install set it before Coolify (password login stays on when you had no key). Before Coolify is installed, Docker gets its address pools in `/etc/docker/daemon.json` (`172.16.0.0/12` and `192.168.0.0/16`, in networks of 256 addresses), so Coolify's installer does not put every network in `10.0.0.0/8`, which private networks between servers often use.

Coolify needs a server with at least 2 vCPU, 2 GB of memory and 30 GB of disk. Building apps on the server takes more, so give it 4 GB or more if you build there.

Coolify updates itself once a day when a new release is out. `rc update` runs Coolify's own upgrade at once when a newer stable release is out, waits until the new version answers, and checks again that sign-up is off. `rc status` shows the Coolify version that runs, the dashboard's address (the domain set in Coolify's settings) and Coolify's containers, `rc logs` follows Coolify's app, with its realtime server (`rc logs coolify-db`, `coolify-redis`, `coolify-proxy` or `coolify-sentinel`, Coolify's metrics agent when it is on, follows the others), and `rc restart` restarts Coolify's app container only: its database, its proxy and the apps you deployed keep running. It waits until the dashboard answers on its address, also after you changed its domain in Coolify. Coolify keeps its files in `/data/coolify` and its database in the `coolify-db` volume: back up both. Coolify can also back up its own database from its **Settings**.

### hermes

[Hermes Agent](https://github.com/NousResearch/hermes-agent) by Nous Research, an AI agent that runs on the server and that you talk to on Telegram, Discord or Slack. It runs from Nous Research's official image, pinned to the release installed, with its data in the `vps-apps-hermes_data` volume.

Set it up on the page at `https://<your host>/_server/`; `https://<your host>/` leads there, and to the Webapp at `https://<your host>/app/` while the Webapp is on. It is a [server page](#the-server-page): it shows nothing before a login with the server's root password, until the Webapp is first served on the server's address. From then on the page no longer takes the root password: log in over SSH as root and run `rc hermes page`, which prints a link that opens the page once, in one browser, within 10 minutes (below, [Why the page stops taking the root password](#why-the-page-stops-taking-the-root-password)). On the page:

- **AI provider.** OpenRouter, OpenAI, Anthropic or any OpenAI-compatible address, with your API key and the model to use.
- **Telegram, Discord or Slack.** Your bot's token (for Slack, the bot token and the app-level token) and the users the agent answers there, by their ids, which the server pins (below). Each platform's section says where to find them.
- **Webapp.** Hermes Agent's own web app, its mode and how you sign in to it (below), and a button that signs every browser out.
- **SSH login.** How to log in with an SSH key and turn the password login off. The install does not change how you log in over SSH; the page shows the commands, and you decide.

Saving a form applies it, checks the agent would start with it, as its next start would (when the check itself cannot run, the page says so and the agent is not restarted), restarts the agent and waits until it has started; after a chat platform's change, it also waits up to a minute and a half for Hermes Agent to connect to that platform, and after a change that puts the Webapp on the internet, up to four minutes for the Webapp to answer (when it has not by then, the page says it is still starting, and when the agent stopped meanwhile, it says so at once). The page then shows what is in force, or what went wrong, a token the platform refused included ("Hermes could not connect to Telegram: the token was refused"). Hermes Agent keeps running when a platform cannot connect: it sets that platform aside until its next restart, and the others keep working. `rc status` says whether each platform set up is connected. Keys and tokens are never shown again: their fields stay empty, and say a value is saved. Leave a field empty to keep the saved value. For other providers and every other setting, log in over SSH as root and run `rc hermes setup`, Hermes Agent's own setup. Who may talk to the agent on a platform the page does not offer is set with `rc hermes allow <platform> <ids>`, never in `rc hermes setup` (below). Telegram, Discord and Slack are the chat platforms this app offers and tests; `rc hermes setup` can add Hermes Agent's others, untested here. When `rc hermes setup` leaves settings the agent would not start with, the agent is not restarted, keeps running with the settings it had, and `rc hermes setup` prints which setting to change and to what. WhatsApp is one: by default it lets strangers ask for a pairing code in a chat and in a group, so set both its `dm_policy` and its `group_policy` to `allowlist`, and the numbers that may talk to it with `rc hermes allow whatsapp <numbers>`. A group allow-list cannot be set on this server, so its groups answer nobody.

The agent answers only the users you allow. A bot with nobody allowed is refused, and the agent will not start when its settings would let everyone in, let other bots in, answer strangers (a pairing code included), or turn on a way in that Hermes Agent does not check against an allow-list (its relay, A2A). That is checked every time the agent starts, in its settings as written and as Hermes Agent itself reads them, in every profile. The lock-down settings (such as secrets redacted in what the agent logs and says, no installs of missing packages on demand, no update or plugin checks) are pinned by the server (below), in every profile too; the agent does not start with `HERMES_REDACT_SECRETS` set to anything but true, which Hermes Agent reads before them, nor with `HERMES_IGNORE_USER_CONFIG` turned on, which makes Hermes Agent ignore `config.yaml` and run on its own defaults. The check reads the settings the way the agent's gateway does: it builds the environment with Hermes Agent's own functions, in the gateway's order, from the `.env`, then `.op.env` where the `.env` sets nothing, then each top-level line of `config.yaml` where neither does, and refuses a setting in any of them, saying where it came from. The agent does not start when `HERMES_CONFIG_BACKEND` names another config backend than `config.yaml` (`file`): its settings would come from somewhere the check does not read. That is decided before anything else is read, so the check never contacts another backend. The check never runs the commands of a `secrets:` source. When the check refuses them, the agent does not start: `rc status` and `rc restart` say why, and the agent tries again every five minutes, so a setting you fixed over SSH is picked up on its own (`rc restart` picks it up at once). Who is on an allow-list is your choice; people you have not allowed get no answer.

The settings that decide who gets in are pinned by the server, in two files only root writes, a `.env` and a `config.yaml` in `/opt/vps-apps-data/hermes/managed`, which the agent's container reads and cannot change. They are Hermes Agent's managed settings (`HERMES_MANAGED_DIR`, set in the container alone): it applies the `.env` over everything else it reads and merges the `config.yaml` over its own, in every profile, and its own writers refuse what they hold. The server writes both from values of its own, never from what the agent says: every allow-list and allow-all switch Hermes Agent 1.0.8 reads, on every platform (the names from a list of the server's and from Hermes Agent's platform registry, which only names them), no other bots, no answer to strangers, its relay, where its API server listens, secrets redacted, `config.yaml` as the only config backend, no installs on demand, no update or plugin checks, the Webapp's settings that Hermes Agent takes from the environment, and no sign-in to the Webapp with a session token. So a `secrets:` source (a command, 1Password), `.op.env`, a profile or a line of `config.yaml` that sets one of them has no effect: checked on Hermes Agent 1.0.8, a command that lets everyone in and adds a bot token leaves the allow-lists as pinned, and that bot answers nobody. The allow-lists are yours, set in one of two ways: on the page for Telegram, Discord and Slack, or over SSH with `rc hermes allow <platform> <ids>` for any platform the server pins, the ids separated by spaces (no id: nobody). Both check the ids, pin the list, then check the settings and restart the agent; the page and `rc hermes allow` take the same ids for Telegram, Discord and Slack. An allow-list in the agent's own `.env` has no effect, since Hermes Agent reads the pinned one: the check notes it, and the agent starts. An allow-list in `config.yaml` for a platform the server does not pin (WhatsApp among them) is refused: set it with `rc hermes allow`. `rc hermes setup` sets none: an allow-list it writes has no effect, and a platform it turns on gets its allow-list pinned empty, so set it with `rc hermes allow`. The Webapp's password sign-in is pinned there too, in private mode only: its user name and the scrypt hash of the password, made by this server's code in the page's container, never in the agent's, set on the page or with `rc hermes webapp password`. Switching the Webapp to public or off takes it away. The first `rc update` with this version takes the allow-lists over once, before the agent is made again: from the file an earlier version pinned, else from the agent's `.env`, then takes the allow-lists out of that `.env`, every other line kept as it was. An entry the server does not take there (a `*`, which lets everyone in, or anything that is not an id) is not dropped: `rc update` stops, says which list and entry, and keeps the file pinned before, so set that list with `rc hermes allow` (or fix it with `rc hermes setup`) and run `rc update` again. On a server with no pinned file yet, that list starts empty, and `rc update` says so. Hermes Agent may rewrite its own `.env` in place when it loads it (it sanitizes it), so a line written there can come back changed.

Pairing is off on this server. Hermes Agent lets a stranger ask for a pairing code in a chat and lets you approve it, and an approved user gets in past every allow-list; no setting turns that off. So the server mounts a folder of root's, read-only, where Hermes Agent keeps its pairing approvals (`/opt/vps-apps-data/hermes/pairing`, holding one README), so none can be written there. Each start of the agent removes the files of its other pairing folders, in every profile, and the agent does not start with an approval left in one. `hermes pairing approve` and the Webapp's pairing page fail on this server: set allow-lists instead.

The check runs at start, and every fifteen minutes while the agent runs ([The watch](#the-watch)). The agent owns its settings: they live in its own data, and it can change files there. So anyone on an allow-list can ask the agent to change its own settings (all but the ones the server pins), and a change made while it runs (by the agent, or by you over SSH) can take effect before the next start, when the check would refuse it. The agent can also run commands and change files in its own container. Allow only yourself and people you trust with the server.

#### The Webapp

The Webapp is Hermes Agent's own web interface: chats with the agent in your browser, its settings and its tools. It has three modes, set on the page or with `rc hermes webapp public|private|off`:

- **Public** (the default). The Webapp answers at `https://<your host>/app/`, over the same HTTPS as the page, once you set up a way to sign in to it; `https://<your host>/` then leads there, and until then it stays off and that address leads to the page. Sign in with **Nous Portal**: the page's button shows a Nous Portal link and a code, you open the link and approve with your Nous account, and the page registers the Webapp's sign-in there for `https://<your host>/app/auth/callback`. While it waits for you, the page's **Stop** button or `rc hermes webapp cancel` ends it. The sign-in signs the agent in to Nous Portal too, and Hermes Agent may switch the agent to Nous Portal's models when it does: the agent's AI provider is kept before and put back after, so the chat platforms keep the model you chose (a model you changed yourself meanwhile is kept, and one kept by a sign-in that was cut off is put back at the next one or at the agent's next start). Or with **your own OIDC provider**, such as Authentik, Keycloak, or an Okta or Auth0 tenant of your own: make an OAuth client there with `https://<your host>/app/auth/callback` as its redirect URL, then give the page its issuer URL (https), its client id and, unless it is a public client, its secret. Anyone who can sign in to that client gets into the Webapp, and most public identity providers sign in anyone with an account unless the client is restricted, so the page takes a client only once you tick "I restricted this client to my own account(s)", whatever its issuer. On Google, that is an app of the Internal type, or in Testing with only your own accounts as test users; on Microsoft Entra, your own tenant's issuer, or an app with "Assignment required" and only your accounts assigned. A password alone is never taken on a public address: the agent does not start with one. While the Webapp is public, the page does not take away its last sign-in through Nous Portal or OIDC (the Webapp would then have no way in on its public address): switch it to private or off first, or set up the other sign-in, then take that one away.
- **Private.** No public address: reach the Webapp through an SSH tunnel, `ssh -N -L 9120:172.30.255.2:9120 root@<your host>`, then open `http://localhost:9120/`. Over Tailscale, run the same tunnel to the server's Tailscale name. Here you sign in with a username and a password of 12 characters or more, set on the page or with `rc hermes webapp password`.
- **Off.** No Webapp.

The page's sign-out button, or `rc hermes webapp sign-out`, signs every browser out of the Webapp. `rc hermes webapp status` shows the mode, the sign-ins set up and, when public, the address and the sign-in callback, and `rc status` says whether the Webapp is on and where.

The page lives under `/_server/` and the Webapp under `/app/`: one name and one certificate serve both. The Webapp answers on the server's own name only, the one its sign-in returns to: a domain added with `rc domain add` serves the page, and its `/` leads to `/_server/`. Changing where the address leads never restarts the page, so you stay logged in to it. The proxy answers `/favicon.ico` itself, with an empty answer, so the Webapp's sign-in page asks for its icon without an error. Every other path (`/sw.js`, `/notification-worker.js`, `/chat`) goes to the page, and so does any other spelling of `/app/` (escaped as `/app%2f`, in capitals, or after a double slash): only a path that starts with `/app/` as the browser sends it reaches the Webapp, and nothing at the site's root ever comes from it. While the Webapp cannot answer yet (for about two minutes after a reboot, while the agent starts), opening `/app/` in the browser shows a short page that says Hermes Agent is starting and reloads itself until the Webapp answers; a request the Webapp's own scripts send gets the Webapp's answer, or the proxy's error, as it is. So nothing the Webapp serves can register a service worker that applies to `/_server/`: Hermes Agent's notification worker is `/app/notification-worker.js`, and applies to `/app/` alone. The page's own cookies are taken off every request the proxy passes to the Webapp, and so are the headers that would tell the Webapp another address or path; the proxy also takes off the Webapp's responses any cookie of the page's, a wider service worker scope and a Cross-Origin-Opener-Policy (the page sends `same-origin`, so a Webapp page that opens the page gets no hold on its window). The page refuses what a script asks of it (only a page you open, or a form you send, gets an answer), and its forms need the page's session. The agent itself, and anything it runs, gets no answer from the proxy at all: not the page, not its login, not the Webapp.

Both are one web origin, and the browser keeps apart only what is listed above. A script the Webapp runs (a flaw in it, or a page it shows that the agent made) can still set a cookie of the page's name in your browser through `document.cookie`, which the page then refuses as not its session, or show an address under `/_server/` in the address bar without leaving the Webapp's page. And while you are logged in to the page, such a script can open it and read it: what it reaches is a page session, never the root password (below).

##### Why the page stops taking the root password

The page and the Webapp share an address, and the Webapp shows what the agent makes, while the agent follows what it is asked in a chat. A page served by the Webapp could show a login form that looks like this page's and send what you type elsewhere: with the server's root password, that is the whole server. So the first time the Webapp is served on the server's address, the page stops taking the root password for good, also when you turn the Webapp off later. From then on, `rc hermes page`, over SSH as root, prints a link that opens the page: it works once, in the first browser that opens it, within 10 minutes. You are over SSH already whenever something needs fixing, and your everyday settings are in the Webapp. The page's session works as before. A flaw in the Webapp that runs a script in your browser can still reach the page while you are logged in to it, so log out of the page when you are done: what it could reach is a page session, never the root password.

##### The watch

Hermes Agent's profiles (`hermes profile`, each a folder under `profiles` in its volume) are checked and locked down like its main settings, each on its own. Its gateway serves a profile within seconds of its folder appearing, without a restart, so a profile you create while the agent runs (`hermes profile create`) runs on Hermes Agent's defaults under the server's pinned settings, unchecked until the next check of the watch (below), within fifteen minutes: the list of profiles is part of what the watch compares, so that check reads the new one, refuses it, and restarts the agent, and the lock-down written at that start covers the new profile too. Meanwhile nobody reaches it: a new profile has no chat platform until you give it a bot token, does not let everyone in, and has the API server off (checked on Hermes Agent 1.0.8). A profile made with `--clone` copies the main settings, the lock-down included. The gateway also builds a profile folder removed while it runs again within seconds, so remove a profile with Hermes Agent's own command, which stops serving it first: `docker exec -u 10000 -e HOME=/opt/data vps-apps-hermes-hermes-1 hermes profile delete <name> --yes`. When it says to run `hermes profile purge-identity <name>`, run `rc restart`, then that command the same way (`docker exec -u 10000 -e HOME=/opt/data vps-apps-hermes-hermes-1 hermes profile purge-identity <name>`): it removes what the gateway still keeps under the deleted profile's name. That command does not remove a profile that is a link (which the agent refuses to start with): remove a link while the agent is stopped, with `docker stop vps-apps-hermes-hermes-1`, then `rm /var/lib/docker/volumes/vps-apps-hermes_data/_data/profiles/<name>`, then `rc restart`.

Every fifteen minutes a timer (`vps-apps-hermes-watch.timer`, `rc hermes watch`) checks the running agent's settings the way its start does, in one process in the agent's container, the pinned settings and the pairing folders included. The full check reads them through Hermes Agent's own code, which takes many seconds of CPU, so it runs when what it reads changed since the last check that passed (the agent's settings, keys and sign-ins, in every profile), when the agent's container is another one, and at least once a day; the timer's other runs compare those files with a fingerprint and cost a fraction of a second. `rc hermes watch` run by hand always runs the full check. Between two full checks the fingerprint does not cover what the check reads outside those files, such as the agent's plugins or a settings overlay an administrator adds, nor a file that is not an ordinary one (that runs the full check). A settings file that is not an ordinary file (a FIFO, a device, a folder), one over 4 MB, a `config.yaml` that is a link, a profile that is a link, or a `profiles` folder that is a link is refused by name before any of Hermes Agent's code reads it, at the start and in the watch alike (`rc status` and the page's changes stop on it too, without waiting). Every check stops itself after five minutes, and two more for each profile (each is checked on its own, for two minutes at most), never more than thirteen, so nothing it runs in the agent's container outlives the watch. At the start, a check that took too long is a refusal, and the agent tries again a few minutes later; in the watch it is treated like a check that cannot run (below), and so is a full disk or a server out of memory. When they were changed into what the agent must not run with (by the agent itself, or over SSH), the Webapp goes off the internet at once and the agent restarts. Its start, which locks down what it can, may put them right: then it runs again, the Webapp is back, and the page and `/var/log/vps-apps-install.log` say what happened. Otherwise its start check keeps it stopped, and `rc status` and the page say why. When the agent's start check had refused already, the watch leaves it to the agent, which tries again on its own; once that try passes, the next watch says on the page that the agent runs again. While the agent does not start, the page says what to do: fix the cause, then run `rc restart` over SSH, or wait for the server's next check, within fifteen minutes. When the settings are fine, it puts the address where it belongs, after a reboot too. When the check cannot run against the agent's code at all (a part of Hermes Agent it reads is gone), or could not run this time, the Webapp goes off the internet and the agent keeps running; the page and `rc status` say why until a check passes again, and nothing else (`rc update`, `rc domain add`, a change from the page) brings the Webapp back before that. The next check that passes brings it back, within fifteen minutes. When the check could not run three times in a row, the fault is taken as one that stays, and the agent restarts as for settings it must not run with: its start check, which refuses what it cannot check in time, decides, and the page says what came of it. That restart happens once for such a fault: when the check still cannot run three times in a row after it, the agent is not restarted again and the Webapp stays off the internet until a check passes, and `rc status` and the page say so. When the agent's start check is still running at the end of a restart's wait, from the watch or from a change, the page says so, and the next watch says whether it passed or refused. The page heads what the watch writes "The server's check", apart from the outcome of a change you made, and a change whose restart is still being checked "Still checking". When the page says the agent is being checked or does not start and its container is gone, the next watch says the agent does not run, and to run `rc restart` over SSH: nothing starts a stopped agent on its own. Once `rc restart` has the agent running again, it says so on the page itself. A check that ends any other way (killed for lack of memory, a crash, no answer) is treated as a check that could not run this time: the Webapp goes off the internet, and it counts toward the one restart. When the agent's container stopped or restarted while it was being checked, nothing is counted: the Webapp is off the internet until a later turn finds the agent running and checks it. The watch catches settings that drifted, not an agent that turned against you: it runs in the agent's own container, which the agent can change. It skips its turn while another change is applied; run by hand then, `rc hermes watch` says so and fails, since it checked nothing. Every turn says what it did in one line, kept by `journalctl -u vps-apps-hermes-watch` (and shown on the terminal when run by hand); `/var/log/vps-apps-install.log` gets a line when something changed.

Only the Webapp is served. Hermes Agent's older dashboard (port 9119), the community `hermes-webui` and an API server on a public address are refused: the agent does not start with them. Only the proxy reaches the Webapp, on a network of its own (`vps-apps-hermes-web`, 172.30.255.0/29) where the agent and the proxy reach each other and nothing else, and the Webapp trusts the proxy's one address on it (172.30.255.3) for the visitor's address. No port of the agent is published.

**The API server** (port 8642, an OpenAI-compatible API to the agent) is off, and the page cannot turn it on. To turn it on, log in over SSH as root:

```bash
docker exec -u 10000:10000 -e HOME=/opt/data vps-apps-hermes-hermes-1 /opt/hermes/bin/hermes config set API_SERVER_KEY "$(openssl rand -hex 32)"
docker exec -u 10000:10000 -e HOME=/opt/data vps-apps-hermes-hermes-1 /opt/hermes/bin/hermes config set platforms.api_server.enabled true
rc restart
```

It listens on 127.0.0.1 inside the agent's container only, for what runs there. The agent does not start when its key is shorter than 32 characters or it would listen on another address.

#### What the agent can reach

Nothing of Hermes Agent listens on the internet but the Webapp behind the proxy, as above. The agent connects out, to your AI provider, the chat platforms and the web pages and services its tools use, but the server's firewall keeps it from the server itself (its SSH, this page, the other containers' ports), from the cloud's metadata service (169.254.169.254), and from every network but the internet (a VPN, WireGuard or private network on the server), also while Docker restarts or is upgraded. So a model server on this same server, such as Ollama on the host, is out of its reach: give it a provider's URL, or one of a model server elsewhere. It runs without the Docker socket, so it cannot reach the server's Docker. It may use the server's memory but 512 MB, with 1 GB of shared memory for its browser, and 1024 processes. Its own update checks, plugin updates and installs of missing packages on demand are off.

Give it a server with at least 2 vCPU, 4 GB of memory and 25 GB of disk (RareCloud's VPS Plus or larger): the image alone takes about 4.2 GB, and on one vCPU every change from the page takes minutes.

`rc update` moves Hermes Agent to the highest 1.x release Docker Hub lists, never to 2.x on its own, after a backup made with `hermes backup` (a zip in `backups` in its volume, the newest three kept; Hermes Agent leaves that folder out of every backup, so none holds an earlier one, and the zips earlier versions left at the top of the volume are moved there; restore one with `hermes import /opt/data/backups/<zip>`) once the new release is pulled; a pull that fails makes none, and `rc update` says the move only once it happened. When the backup fails, the agent stays as it is, and what the backup said is in `/var/log/vps-apps-install.log`. Before the agent restarts, the new release checks your settings as its start will see them, after the lock-down settings are written back: when the agent would not start with them, the agent stays on the release it runs, `rc update` updates everything else and then fails, saying so, and later runs of `rc update` skip that release until a newer one is out, or an update of this app changes the check (what the check said is in `/var/log/vps-apps-install.log`; once you have changed the setting it names, delete `/opt/vps-apps-data/hermes/rejected-release` to try that release again). When Docker Hub cannot be listed, the release stays and `rc update` says so. A timer (`vps-apps-hermes-update.timer`) does the same for Hermes Agent's image alone once a day, so a security release does not wait for your `rc update`: `rc hermes update` runs it at once. A release that does not start with your settings is undone, the agent runs the one before, and the release is skipped as above; one that Docker could not start, or that stopped after it started, is undone too and tried again the next day. One whose check could not run at all (Hermes Agent's code is not what the check knows) is undone and tried again the next day too, and the timer reports it as failed only the first time; `rc status` names it and since when. A check that could not run this time (it took too long, the disk was full) is not held against the release either: it is tried again at the next update, and once that happened three updates in a row, `rc status` says so; a change from the page that hits one asks you to send the form again, and `rc logs hermes` says why when it happens again. When the agent runs another image than its `.env` names (an `rc update` that stopped half way, or a hand edit), every update moves from the image it runs, by that image's own tag, and checks the other one like any new release; nothing else, `rc domain add` and a change of the Webapp's mode included, starts it. The image the agent runs is read from its container, a stopped one too; the `.env` is taken only when there is none, and the install log says so. When an update, or the undoing of one, writes another image or tag into the `.env` than it named before (one you set by hand), `rc update` and `rc hermes update` say so, and so does the install log. The agent's container carries the tag it was started from (a label, `vps-apps.image-ref`), so the first `rc update` on a container made before that label, or one that writes a new tag for the image the agent already runs, makes the agent's container again once, on the same image. Each of those tries backs the agent's data up first, before the new release's check writes the lock-down settings into its volume, so the backup holds what the agent did on the old release meanwhile, with the settings that release left; it replaces the backup the previous try of the same release made, so tries that fail day after day do not push your older backups out of the newest three. A move that completed is not such a try: a later move to the same release keeps its backup. A check that refuses it (a `config.yaml` that cannot be read or written, a profile that is a link, included), or a backup that fails, ends that and is reported as a failure. `rc update`, `rc restart`, `rc domain add`, `rc hermes setup` and every other change from the page, `rc hermes` or the timers run one at a time: each waits up to fifteen minutes for the one before, saying that it waits, then gives up and says so, and the watch skips its turn. What it did is in `/var/log/vps-apps-install.log` and in `journalctl -u vps-apps-hermes-update`. A `HERMES_IMAGE_REF` set by hand to `latest` or `stable` follows that tag, to 2.x too, with the same check first. Your settings and keys are in the volume and stay through every update. When an update of vps-apps changes the code the agent's and the page's containers run (`hermesctl.py`, `page.py`), `rc update` makes those containers again, so the checks never run older code than the one installed; it does so even when it cannot update an image (Docker Hub's limit of 100 pulls an hour for one address, for example), and then fails saying no image changed. `rc status` says when a running container still runs other code than the server's. `rc update` asks the registries for each image's digest with a HEAD request, which Docker Hub does not count as a pull, so an `rc update` that finds nothing new counts none. `rc status` names the model and each chat platform set up, with its number of allowed users and whether it is connected, and says why the agent does not start when its settings are refused. When the running agent's settings cannot be read (it is down, or its start check has not passed), it gives the Webapp's mode the agent's `.env` names, as configured. `rc logs hermes` follows the agent, and each change from the page is in `journalctl -u vps-apps-hermes-apply` (one may take over an hour: the change before it, a Nous Portal sign-in waiting for you, the check of the new settings, and the agent's restart). Add more domains with `rc domain add <domain>`: the page answers on every name, behind the same login. The Webapp answers on the server's own name only, since its sign-in is registered there.

## The server page

Qdrant, PostgreSQL, MariaDB, Valkey, Hermes Agent and the runner apps serve a page of their own, for what the app has no web login for: Qdrant's API key, the PostgreSQL, MariaDB and Valkey passwords and connection details, the runner's registration, and Hermes Agent's AI provider and chat bots. The page's login is one field, **the server's root password**, the one root uses over SSH. Change root's password, with `passwd` over SSH or from your hosting panel, and the page takes the new one at once. On a server whose root account has no password at all (some providers' cloud images have none), the page takes the password you set when you ordered the server instead, and only there: the install keeps it only when root has no password, and `rc update` removes it once root has one. Once the password check has seen a root password, it never takes the ordered password again, even if root's password is removed later; it keeps that note in `/var/lib/vps-apps-auth`. A locked root password (`passwd -l`) opens nothing, and neither does an expired one: log in over SSH once to set a new one.

- **Wrong passwords.** Five wrong passwords from one address lock it out for a minute, and each further wrong password once the lock is over doubles it, up to an hour. A right password, or a day without a wrong one, starts the address over. A locked address is refused at once, without checking the password. Locked yourself out? Over SSH, `systemctl restart vps-apps-auth` lifts every lock.
- **Many addresses at once.** When wrong passwords come from many addresses, the server checks one password at a time and makes the gap grow: one every 3 seconds past 20 wrong passwords in 10 minutes, every 10 seconds past 100 in an hour, every 30 seconds past 500 in a day. A login that comes before its turn is answered at once with how many seconds to wait, so no one waits behind someone else's guess. At worst that is about 3,250 guesses on the first day and 2,880 a day after that, for the whole server. A long, random root password stays out of reach of that. An attacker with a few hundred addresses can take nearly every turn, so an address that logged in with the right password in the last 30 days skips the wait: from where you logged in before, you get in at once. It still has its own limit of five wrong passwords, and one wrong password from it ends this until its next right one. Anyone else is told to wait while the attack lasts and may not get a turn: a first visitor, you from a new address, and everyone after a restart of `vps-apps-auth` or of the server, since it keeps the addresses in memory only (the latest 1,000). SSH is the other way in; there, `systemctl restart vps-apps-auth` ends the brake until the attack builds it up again.
- **IPv6 visitors.** The limit counts each visitor's own address, which the page gets from the proxy. The proxy's network carries IPv4 only, so every visitor who reaches the server over IPv6 counts as one address, and five wrong passwords over IPv6 lock out everyone who comes over IPv6 (IPv4 visitors are not affected). See [IPv6 visitors share one address](#ipv6-visitors-share-one-address) for the way around it.
- **The session.** A login gives a session cookie (HttpOnly, Secure, SameSite=Strict). It ends after 30 minutes without a click, after 12 hours in all, at **Log out**, when the page restarts, and within 5 minutes once root's password changes or `vps-apps-auth` restarts. Every form carries a value that ties it to your session.
- **What checks the password.** The page itself never sees a password hash and never has root rights: it runs as an unprivileged user in a container with a read-only file system and no capabilities, and asks `vps-apps-auth`, a small service on the server, whether the password is root's. That service runs as its own user, which may read the password hashes in `/etc/shadow` and has no other special rights, has no network, and answers on a socket that only the page and root can reach. Its code is a copy that root owns. It logs the time, the client address and the result, never a password.

## The `rc` command

```text
rc status                       install status and the app's containers
rc logs [service]               follow the logs
rc update                       refresh each image to its tag's newest digest and restart
rc restart                      restart the app's containers and wait until the app answers
rc occ <args>                   Nextcloud only: run occ, Nextcloud's command line
rc psql [args]                  PostgreSQL only: run psql on the server as the superuser, postgres
rc mariadb [args]               MariaDB only: run the mariadb client on the server as root
rc valkey [args]                Valkey only: run valkey-cli on the server as app
rc valkey policy [<policy>]     Valkey only: show or change the eviction policy
rc vectordb                     Open WebUI only: say where document vectors are kept
rc vectordb qdrant <url>        Open WebUI only: keep them in a Qdrant (its API key on stdin)
rc vectordb chroma              Open WebUI only: keep them in its built-in database again
rc hermes setup                 Hermes Agent only: its own setup, for everything the page does not offer
rc hermes allow <platform> [<id>...]  Hermes Agent only: who may talk to the agent on a chat platform (no id: nobody)
rc hermes page                  Hermes Agent only: a single-use link that opens the setup page
rc hermes webapp <mode>         Hermes Agent only: the Webapp public, private or off
rc hermes webapp nous|cancel|password|sign-out|status  Hermes Agent only: the Webapp's sign-in
rc hermes update                Hermes Agent only: its image to the newest 1.x release now (a timer runs it daily)
rc hermes watch                 Hermes Agent only: check the running agent's settings now (a timer runs it every fifteen minutes)
rc port open <port>[/tcp|/udp]  open a port to every address (SSH, 80 and 443 are always open)
rc port close <port>[/tcp|/udp] close it again
rc port list                    show open ports
rc domain add <domain>          serve the app on one more domain
```

`rc restart` stops the app's own containers and starts them again as they are (the app before its database, and the database first on the way up), with nothing pulled or changed, then waits up to five minutes for the same check the installer waits for, and says `ready` or that the app does not answer yet. On a PostgreSQL, MariaDB or Valkey server it waits for the server page and for the database to answer over TLS. On a Hermes Agent server it waits for the setup page and for the agent to run. On the two runner servers it waits for the registration page to answer, and on a GitHub runner server it restarts only that page: the runner itself is the `vps-apps-ghrunner.service` unit, which `systemctl restart vps-apps-ghrunner.service` restarts. It refuses while the install is still running.

On a Node.js server, `rc status` shows Node.js, PM2 and PM2's list, and whether your app answers on port 3000, `rc logs [app]` follows PM2's logs, `rc restart` reloads every app PM2 runs, and `rc update` updates Node.js within its major version and PM2, never your app.

On a Python server, `rc status` shows the Python of your app's `.venv`, uv's version and the state of `app.service`, `rc logs` follows its journal, `rc restart` restarts it, and `rc update` moves uv to the version this code pins, never your app.

On the Docker server, extra domains go on your own containers with the labels above, `rc status` also lists your containers, and `rc logs <container>` follows one of them. `rc logs landing` follows the installer's page, so a container of yours named `landing` is `rc logs container:landing`. WordPress serves one address only, so `rc domain add` refuses there, and so does Coolify, whose domains are set in its dashboard.

## How it works

The installer runs a fixed list of steps: network, packages, swap, kernel settings, Docker, firewall, proxy, SSH, login message, then the app. Each finished step leaves a marker, so a second run picks up where the first one stopped. The network step makes IPv6 work, at install and at every boot, on servers whose IPv6 gateway lies outside the server's own prefix, as some hosting panels set it up.

A package upgrade never restarts the installer, even one that unattended-upgrades or another process runs during the install, and it never restarts the few vps-apps services that must not be cut short either (`/etc/needrestart/conf.d/vps-apps.conf`). Services that use a library the install upgraded are restarted at the next package upgrade, for example when the automatic security updates next install one.

The automatic updates wait while the installer runs. A server made from an older image boots with many packages behind, and its first automatic upgrade would otherwise hold apt for twenty minutes or more before the app could install. So the installer stops the apt-daily timers and asks a running upgrade to stop between two packages (nothing is killed), then waits for apt's locks. When the install ends, the timers start again, ready or not, and once the app is ready one upgrade run starts in the background, so the security updates land right after. On a Hermes Agent server, all of that starts an hour after the app is ready instead (a transient `vps-apps-apt-resume.timer`, which tries again every five minutes until they started, twelve times at most; a reboot before then starts the timers at boot, and `vps-apps-apt-resume-boot.timer` starts the upgrade run ten minutes after that boot), so the upgrade run does not slow the first changes you make on its page. The timers are stopped, never disabled, so a reboot brings them back too.

Images are pinned by digest at install. `rc update` looks up the tag of each image, the app's and the proxy's, and moves to the digest that tag points to now. The app's images and the proxy's are pulled before anything restarts. When they cannot all be pulled (Docker Hub's limit, for example), the `.env` files name the images they named before (only those lines are put back, so a setting changed meanwhile stays), nothing is restarted, and `rc update` fails saying so: run it again later. The proxy, Caddy, runs from a fixed release tag, so it changes only when that release's image is rebuilt; the Docker socket proxy beside it follows its `latest` tag. Each app's section says which tag the app follows and how far `rc update` moves it. App data and the proxy's certificates live in Docker named volumes, so back those up.

### IPv6 visitors share one address

The proxy's Docker network is IPv4 only. Docker passes a connection that arrives over IPv6 on to the proxy from an address of its own (its userland proxy: see Docker's [port publishing](https://docs.docker.com/engine/network/port-publishing/)), so the apps see every visitor who comes over IPv6 as that one address. Visitors over IPv4 keep their own. The login limits that count per address, in WordPress and Grafana, therefore count all IPv6 visitors together: someone guessing passwords over IPv6 gets no extra tries from it, but can keep everyone who signs in over IPv6 refused for as long as the lock lasts. The way out is to give your domain an A record only, without an AAAA record, so every visitor connects over IPv4 and is counted by their own address.

## Move a server to newer code

A server keeps the code it was installed with. To move it to the release on `stable` now, as root:

```bash
VERSION="$(git ls-remote https://github.com/RareCloudio/vps-apps refs/heads/stable | cut -f1)"
if [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
  cd /opt/vps-apps &&
    curl -fsSL "https://codeload.github.com/RareCloudio/vps-apps/tar.gz/$VERSION" | tar -xz &&
    chmod 0700 "vps-apps-$VERSION" &&
    mv "vps-apps-$VERSION" "$VERSION" &&
    ln -sfn "/opt/vps-apps/$VERSION" /opt/vps-apps/current &&
    rc update
else
  echo "could not read the stable commit; nothing changed, try again" >&2
fi
```

The new code's folder is root's alone (0700), as the first-boot installer leaves it. Run `rc update` in the same session, right after the link: it adds the settings the newer code needs to the app's `.env` (a pro n8n server needs them before `rc status` or `rc logs` work again), then updates the images. This moves `rc` and the app to the new code; the installer's base steps do not run again, but `rc update` writes the login message and the proxy's base Caddyfile of the new code, and on a server from an earlier release it moves the status file to its new name, `app-status`. The status keeps answering at both paths.

On a Forgejo server installed by an earlier release, once `rc update` has run, your account password works only in the web sign-in. Git over HTTPS, Git LFS, the package registry login and API clients need an access token instead, made in **Settings** > **Applications**, or use git over SSH with your key.

## Made for RareCloud

RareCloud sells these servers ready-made: you order one with an app, the first-boot recipe runs this installer from the `stable` branch, and the server is ready with your HTTPS link. [Have a look](https://rarecloud.io/one-click-apps/?utm_source=github&utm_medium=readme&utm_campaign=vps-apps).

## Contributing

New apps, improvements, fixes, docs, tests and security reviews are all welcome. To propose an app, open an issue with the "Propose an app" form first, so we can agree on the image and the admin account before you write code; a small fix can go straight to a pull request. [CONTRIBUTING.md](CONTRIBUTING.md) shows how an app is put together, the bar every app meets and how to run the same checks as CI. Found a vulnerability? Please report it privately, as [SECURITY.md](SECURITY.md) explains.

The quickest local test run, with Docker: `docker build -f tests/Dockerfile -t vps-apps-test . && docker run --rm vps-apps-test`. CI is the source of truth.

## Contributors

Maintained by [RareCloud](https://github.com/RareCloudio). Thank you to everyone who makes these apps better: code, docs, tests, reviews and security reports all count.

Sending a pull request? Add yourself here in the same pull request, one line at the end of the list. You can link your company or your own website too:

```markdown
- Your Name ([@your-handle](https://github.com/your-handle)), [Your Company](https://example.com): what you contributed, in a few words
```

The website link is optional; leave out `, [Your Company](https://example.com)` if you do not want one. Add yourself once and update your line later; we may edit or remove a link that does not point to your own site or company.

<!-- Contributors: one line each, in the form above, newest at the end. -->

- George ([@SysNestor](https://github.com/SysNestor)), [NetworkWhois](https://networkwhois.com): installation troubleshooting documentation.
- Catalin D. ([@catalingmn](https://github.com/catalingmn)), [KubeSage](https://kubesage.com): a local test runner that passes, and tests that skip without Docker.

## License

MIT
