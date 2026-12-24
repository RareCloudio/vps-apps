# Contributing to vps-apps

Thanks for taking a look. vps-apps gets better with every app, fix and review people send, and
you do not need to work at RareCloud to send one.

We welcome:

- **New apps.** Something you self-host and wish installed itself this well.
- **Improvements to existing apps.** Better defaults, an update path, a setting people ask for.
- **Bug fixes**, in the installer, the base layer, `rc` or an app.
- **Docs.** A README section that is wrong, unclear or missing.
- **Tests**, for behavior the suite does not cover yet.
- **Security reviews.** Read an app's setup and tell us what you would attack. Report a
  vulnerability privately, as [SECURITY.md](SECURITY.md) says, never in a public issue.

Apps merged here work for everyone who runs the installer, and RareCloud may also offer them on its
servers.

For a new app, open an issue with the **Propose an app** form first, so we can agree on the image,
the admin account and the scope before you write code. A small fix can go straight to a pull
request.

## How the repo is laid out

| Path | What it is |
| --- | --- |
| `install.sh` | The installer: checks the arguments, records them in `/etc/vps-apps/app.env`, then runs the steps in order |
| `lib/` | Shared helpers: paths, logging, atomic writes, steps and status, images, compose, apt, needrestart |
| `base/` | The base steps (`05-network.sh` to `80-motd.sh`), the proxy (`base/proxy/`) and the files they install (`base/files/`) |
| `apps/<slug>/` | One directory per app. `apps/_runner-common/` is code shared by the two runner apps, and `apps/_page-common/` the server page (a login with the root password) shared by the apps that serve a page of their own; neither is an app |
| `bin/rc`, `bin/rc.d/` | The `rc` command, one file per subcommand |
| `recipe/recipe.sh.tmpl`, `bin/render-recipe` | The first-boot recipe a hosting panel runs once, and the script that fills in its app, mode and version. Its bootstrap downloads the commit the `stable` branch points at (or the commit the recipe names) and runs `install.sh`. See [Releases and the first-boot recipe](#releases-and-the-first-boot-recipe) |
| `tests/` | The bats suite, with stand-ins for `docker`, `curl`, `systemctl` and the rest in `tests/stubs/` |
| `tests/e2e/` | The smoke test for a real server (`vps-smoke.sh`) and its run log |
| `scripts/` | `lint.sh`, `check-compose.sh` and `check-caddyfile.sh`, shared by CI and your machine |

An install runs these steps, each once: network, packages, swap, sysctl, docker, firewall, proxy,
ssh, motd, then the app's four: `app_prepare`, `app_up_setup`, `app_create_admin` and
`app_expose`. After the steps, `install.sh` calls the app's `app_ready_check` every 5 seconds, for
up to 5 minutes, until the app answers.

Each step runs in a subshell with `set -e`. The first failing command fails the step, and the
status page then says `failed:<step>`. A finished step leaves a marker in
`/var/lib/vps-apps/steps/`, and a second run of `install.sh` skips it. So a hook cannot set a
variable for a later one, and every hook must be safe to run again after it was cut short.

## Add an app, step by step

The best models are `apps/uptimekuma/` (one container, a first-run setup made over loopback) and
`apps/grafana/` (several containers, config files, secrets generated on the server, and its own
`rc update` hook). `apps/forgejo/` shows an app that opens one extra public port.

### 1. Pick the slug

The slug is the app's name in lowercase letters and digits, with no hyphen, underscore or space:
`uptimekuma`, `ghrunner`. It is the `--app` value, the directory `apps/<slug>/`, the data
directory `/opt/vps-apps-data/<slug>/`, the compose project `vps-apps-<slug>` and so the volume
names `vps-apps-<slug>_<volume>`. A directory that starts with `_` is never an app: `install.sh`
and `rc` load `apps/<slug>/app.sh` only for a slug on their allowlist.

### 2. Write the app's files

| File | What goes in it |
| --- | --- |
| `app.sh` | The hooks below. It is sourced by `install.sh` and by `rc`, never executed. Start it with a comment that explains the order that keeps the app safe, as the existing apps do |
| `compose.yml` | The stack with `name: vps-apps-<slug>`. Each image is `${<NAME>_IMAGE:-repo:tag}`. No caddy labels, and nothing published except on `127.0.0.1` (as Grafana does for its Prometheus). Data lives in named volumes |
| `compose.setup.yml` | Used until the app is exposed: publishes the app's port on `127.0.0.1` only, so `app_create_admin` can reach it and nobody else can. An app with nothing to set up first can skip it (the runner apps do) |
| `compose.expose.yml` | Used once the app is exposed: joins the external `web` network and carries the two caddy labels (below). No public port, unless `app_expose` opens it in the firewall (as Forgejo does with 2222 and PostgreSQL with 5432) |
| `env.tmpl` | The app's `.env`, with `@KEY@` placeholders that `app_prepare` fills in: the image pairs, generated secrets and `VA_SITE_ADDRS="@VA_SITE_ADDRS@"` |
| anything else | Config files the app mounts. `app_prepare` copies them under `/opt/vps-apps-data/<slug>/` and compose mounts them read-only (see `apps/grafana/`) |

The caddy labels in `compose.expose.yml`:

```yaml
    labels:
      caddy: ${VA_SITE_ADDRS:?VA_SITE_ADDRS is not set}
      caddy.reverse_proxy: "{{upstreams 3001}}"
```

### 3. Write the hooks

The contract is described at the top of `apps/docker/app.sh` and in `rc_load_app` in `bin/rc`.

| Hook | Called by | What it does |
| --- | --- | --- |
| `app_prepare` | step `app_prepare` | Writes the app's files and its `.env` under `/opt/vps-apps-data/<slug>/`, mode 0600 when it holds a secret. Once: an existing `.env` is kept, so a rerun keeps the same digests and secrets |
| `app_up_setup` | step `app_up_setup` | Starts the stack without exposure |
| `app_create_admin <pwfile>` | step `app_create_admin` | Creates the first account from the password file, over loopback. Where the app allows it, it then logs in with that password, so a retry after the account was made passes only when the password opens it |
| `app_expose` | step `app_expose` | Refuses unless the app is safe to put on the internet, then writes the marker `exposed`, calls `set_site_mode app` and starts the stack with `compose.expose.yml`. When that start fails, it takes the stack down, removes the marker and calls `set_site_mode failed` |
| `app_ready_check` | `install.sh`, after the steps | Returns 0 when the app answers healthy over HTTPS on its own name: `curl --resolve "$VA_HOST:443:127.0.0.1" "https://$VA_HOST/..."` |
| `app_restart_check` | `rc restart`, optional | One try of a readiness check that needs no password file, since `rc` has none; `rc restart` repeats it until its wait ends. Define it when `app_ready_check` logs in with the install password, or would fail once the customer changed a password (`postgresql`). Without it, `rc restart` waits for `app_ready_check` (for the runner apps, for their page to answer) |
| `app_compose_files` | `rc`, and every hook through `compose_run` | Prints the compose files in use, one absolute path per line: the expose file only once the marker exists |
| `app_domain_added <domain>` | `rc domain add` | Applies `/etc/vps-apps/domains` to `VA_SITE_ADDRS` (and to any URL setting the app has), then recreates the app |
| `app_domain_check <domain>` | `rc domain add`, optional | Returns 1 with a message when the app takes no extra domain (`docker`, `wordpress`) |
| `app_fill_env <env>` | `rc update`, optional | Adds to the `.env` what a newer release of the app needs, keeping every value (`n8n`, `forgejo`, `wordpress`, `qdrant`, `grafana`) |
| `app_update_env <env> <out>` | `rc update`, optional | Writes what the `.env` becomes, for an app whose tag alone cannot keep it on one major version or one release line (`n8n`, `grafana`, `openwebui`, `qdrant`, `postgresql`, `glrunner`). Without it, `rc update` re-resolves every image from its tag |
| `app_update_host` | `rc update`, optional, first | Brings what the app keeps on the host (users, systemd units) up to what this code needs, on a server installed by an earlier release (the server page's apps). A failure stops `rc update` before anything else changes |
| `app_update_config` | `rc update`, optional, once the new images are pulled | Writes the config files the app's containers read when they start (`grafana`: Tempo's settings and Grafana's data sources), before they start again. A failed pull stops `rc update` before it, so no file names a container that is not there yet; a failure of the hook stops `rc update` before any restart |
| `app_update_check` | `rc update`, optional, last | Proves, once everything is up, that the app is still safe to face the internet (the server page's login). On a failure it leaves the app closed (the page stopped), and `rc update` fails |
| `app_status` | `rc status`, optional, last | Prints the app's own lines after its containers, for what the customer must see on the server (`postgresql`: when its TLS certificate expires, with a warning under 14 days; `coolify`: its version and its own containers). Its failure does not fail `rc status` |
| `app_own_proxy` | `rc update`, optional | Returns 0 when the app brings its own proxy on 80 and 443 and has taken them from the base proxy in `app_expose` (`coolify`, with `proxy_compose down`). `rc update` then leaves the base proxy alone: it never resolves, pulls or starts it |
| `app_self_update` | `rc update`, optional, before `app_update_check` | Updates an app that has its own update path (`coolify`: Coolify's own upgrade), once its containers are up. A failure makes `rc update` fail |
| `app_restart` | `rc restart`, optional | Restarts an app whose containers are not in its compose stack (`coolify`) instead of `docker compose stop` and `start`; `rc restart` then waits for its check as usual |
| `app_logs [name]` | `rc logs`, optional | Follows the logs of an app whose containers are not in its compose stack (`coolify`), instead of `docker compose logs` |

Use the shared helpers instead of your own: `p <path>` around every path (the tests run in a temp
root through `VPS_APPS_ROOT`), `log` (it writes `/var/log/vps-apps-install.log`),
`write_atomic <dest> <mode>`, `resolve_image_digest`, `compose_run`, `valid_hostname` and
`set_site_mode`. The hooks get `VA_HOST`, `VA_IP` and `VA_ADMIN_EMAIL` from `install.sh`.

### 4. Add the slug everywhere it is allowlisted

The app list is spelled out on purpose in each entry point, so a typo can never load the wrong
code. The one exception is the bootstrap in the first-boot recipe: it lives in the hosting panel for
months, so it only checks that the app is a plain name and leaves the list to `install.sh`, and a
new app needs no new recipe. `git grep -n uptimekuma -- ':!apps/uptimekuma' ':!tests/app_uptimekuma.bats' ':!CONTRIBUTING.md'` lists
every place an app is named by its slug, and `git grep -in 'uptime.kuma'` the places that use its
display name (usage text, README prose). They are:

| File | What to change |
| --- | --- |
| `install.sh` | The usage comment at the top, the usage line in `usage_error`, and the `case "$VA_APP"` in `parse_args` with its error message |
| `bin/render-recipe` | The usage comment, the usage line in `die`, and the `case "$app"` with its error message |
| `bin/rc` | The `case "$VA_APP"` in `rc_load_env` |
| `base/files/99-vps-apps-motd` | A branch for the login hint shown over SSH: who logs in, and where. Without one, a generic line shows |
| `scripts/check-compose.sh` | Placeholder exports for your `.env` variables, and one `check` line per combination the app runs (`compose.yml` with `compose.setup.yml`, and `compose.yml` with `compose.expose.yml`). The script fails when a compose file is in no combination |
| `tests/args.bats` | The two strings in "an unknown --app names every app", a `parses_as <slug>` test, and the loop in "--mode is rejected with every app but n8n" |
| `tests/recipe.bats` | The two strings and the loop in "render-recipe names every app", and a `renders_and_installs <slug>` test |
| `tests/rc.bats` | A `loads_app <slug>` test, a `motd_for <slug>` test for your login hint, and the loop in "the motd points to the credentials file before any login hint" |
| `tests/e2e/vps-smoke.sh` | The `--app` allowlist, the usage text, the default checks, `app_health_path` and `app_health_ok`, and a check of the app's own (step 7), with its place in `ORDER`, `name_of` and `func_of`. A new check number also needs the `--checks` number filter and its message ("takes numbers from 1 to N"). When the app's main compose service is not named after the slug, map it in the domain check (check 7), as `uptime-kuma` is; when the app refuses extra domains (an `app_domain_check` that says no, as `docker` and `wordpress` do), give it a refusal branch in `check_7_domain` like theirs |
| `base/files/needrestart-vps-apps.conf`, `tests/needrestart.bats` | Only when the app installs a systemd unit of its own (as the runners, Qdrant and PostgreSQL do): give it a decision in the test's `UNITS` table, and exclude it in the conf file when a restart would hurt (it runs apt, or uses a one-time request). The inventory test fails until every `vps-apps-*.service` has a decision |
| `tests/e2e/README.md` | The usage line, the checks table, the health pages, the default checks and a line to run the app |
| `README.md` | The first paragraph, the apps table at the top (with a link to the app's section), the `--app` and `--password-file` rows, and the app's own section (step 5) |

### The server page, for an app with no web login of its own

Some apps have nothing to log in to on the web, or a secret the customer must see without a shell:
Qdrant's API key, PostgreSQL's password, the runner's registration. Do not add a login of your own, and never basic auth with
the order password. Use the shared server page in `apps/_page-common/`:

- `pagelib.py` gives a page its login form, sessions and CSRF. Subclass `pagelib.Handler`, set `title`
  and `post_paths`, and write `app_get` and `app_post`; they run only with a session, and a form's CSRF
  value is checked before `app_post` sees it. Serve it under a path prefix that cannot collide with the
  app's own routes (Qdrant's is `/_server`), and send only that prefix to the page in the caddy labels
  (`apps/qdrant/compose.expose.yml`), with `request_buffers` on that reverse proxy so the page reads
  bodies the proxy has whole.
- The login is the server's root password, checked by `vps-apps-auth` (`auth.py`), which also keeps
  the limit on wrong passwords. Call `page_auth_prepare` (`page.sh`) in `app_prepare`, and
  `page_set_install_password` in `app_create_admin` for a server whose root has no password.
- Anything an unprivileged user runs or reads on the host must be outside `/opt/vps-apps`, which only
  root can enter on a real server: `vps-apps-auth` runs a root-owned copy of `auth.py` in
  `/usr/local/lib/vps-apps-auth`. A container's bind mounts are made by Docker as root, so the page
  reads its mounted code from the checkout without that.
- Run the page like the existing ones: the user `vps-apps-page`, a read-only root file system, no
  capabilities, no Docker socket, `/run/vps-apps-auth` mounted read-only at `/auth`, and nothing
  writable but an inbox on `/run` when the page must ask root for something. A root unit on the host
  (a systemd path unit on that inbox) does the work, trusts nothing in the request, and writes a status
  file the page shows (`apps/_runner-common/register.sh`, `apps/qdrant/newkey.sh`).
- `app_expose` first checks that the password check answers (`page_auth_ready`), then refuses unless
  `page_login_enforced_inside` passes, and `app_ready_check` and
  `app_update_check` prove the login over HTTPS (`page_login_enforced_https`). Give the app's smoke
  check the login through the form with `--root-password-file`, as checks 19, 20, 22 and 23 do.

### 5. Write the README section

Add `### <slug>` under "The apps", in the same order as the `--app` list. Say, in plain words, what
the existing sections say:

- what is installed, and what it runs on (its database, its cache);
- the admin login (the user name, and that it is made before the app is reachable), and that
  nobody can sign up;
- the password rule, and that a strong password is generated into
  `/root/vps-apps-credentials.txt` when yours does not meet it;
- what `rc domain add` does for the app, or that it refuses;
- the image tag the app runs from and what `rc update` does with it;
- the volumes to back up.

### 6. Write the tests (alongside steps 2 and 3)

Add `tests/app_<slug>.bats`. Start from `tests/app_uptimekuma.bats`: it sources the libraries and
the app, stubs `curl` and `docker` where it needs them, and covers each hook. Write a test, watch
it fail, then write the code. Your file should cover what the other app tests cover:

- the `.env` is 0600, carries the pinned image and its ref, and a rerun keeps it byte for byte;
- the image comes from the tag you chose, never `latest`, a beta or a nightly;
- before exposure, the app is on `127.0.0.1` only, with no caddy label and not on `web`;
- after exposure, the labels name exactly the hosts, and no public port is published unless `app_expose` opens it;
- the password is in no compose file, no `.env`, no `docker` argument and no log line;
- the fallback password: generated when the rule fails or the app refuses yours, reused on a retry;
- `app_expose` refuses while the app is not safe, and a failed start rolls back;
- `app_ready_check`, `app_domain_added`, and what `rc update` does with the image.

A few tests run a real `docker compose config`, `node`, `python3` (the runner page) or `perl`
(the needrestart file), and skip when the tool is missing. CI has them all. Check for the tool in
the test itself (`need_real_docker`, in `tests/test_helper.bash`, for Docker): a `skip` inside
`run` or `$(...)` ends only that subshell, and the test goes on and fails.

### 7. Run the smoke test on a real server

`tests/e2e/vps-smoke.sh` installs the app on a real, fresh Ubuntu 24.04 VPS through the same
first-boot recipe and checks it from outside. [tests/e2e/README.md](tests/e2e/README.md) has the
details. In short:

- Use a server you can throw away, from any provider, with only your test SSH key on it. The script
  never creates or deletes a server, and it refuses to run on one that already has
  `/etc/vps-apps`.
- `--version` is a commit GitHub serves from this repo. Push your branch and open the pull request
  first: its head commit can then be downloaded from here, forks included.
- The host name is `<ip-with-dashes>.sslip.io`, which shares one Let's Encrypt limit with everyone
  else, so keep the runs few.
- Give your app a check of its own, the next free number, that logs in as the admin through the
  proxy and proves that sign-up is closed (checks 14 to 23 show how). Then run the defaults:

```bash
tests/e2e/vps-smoke.sh --ssh-key <private key> --ip <ipv4> --app <slug> \
  --version <full commit sha> --password-file <file>
```

Add a row to the run log at the end of `tests/e2e/README.md`: the date, the short commit, the app,
the server (its size, and the provider if you like; no IP address or host name) and the result, for
example `11/11`, with anything that failed and why. If you could not run it, say why in the pull
request.

## The bar every app meets

These are what the existing apps do, and what review checks first.

1. **The admin account exists before the app is reachable from the internet.** The setup stack
   publishes the app on `127.0.0.1` only, and `app_create_admin` makes the account there.
   `app_expose` refuses unless the app proves it is safe (the admin exists, the first-run setup is
   no longer offered, a default password no longer logs in) and only then swaps in
   `compose.expose.yml`.
2. **Nobody can sign up.** Turn sign-up off, and anonymous access with it, in the app's own
   settings, even where that is already the default, so a new default cannot open it. Check it
   before exposing (`grafana_signup_closed`, the Forgejo and WordPress checks in the smoke test).
3. **HTTPS through the proxy labels.** The app joins the `web` network and carries the `caddy`
   labels. Caddy gets and renews the certificate. The app never publishes 80 or 443, and never
   terminates TLS itself on the web. The one exception is a protocol the proxy does not carry: PostgreSQL
   serves TLS itself on 5432, MariaDB on 3306 and Valkey on 6379, with the certificate Caddy obtained
   for the server's name, copied to it by a timer (`apps/postgresql/`, `apps/mariadb/`, `apps/valkey/`). An app that is itself a
   platform with its own proxy, which must route the apps deployed in it (Coolify and its Traefik),
   defines `app_own_proxy`: its proxy takes 80 and 443 from the base proxy in `app_expose`, only
   after the checks of items 1 and 2 passed, and keeps serving the status file on port 80
   (`apps/coolify/`). A failed handover brings the base proxy back. An app that runs on the host
   itself, not in a container (`apps/nodejs/`, `apps/python/`, `apps/laravel/`), has no labels: `lib/host-app.sh` records its port and
   the `web` network, the firewall accepts that port only from the network's subnet on its bridge,
   and the base Caddyfile carries its site block in app mode. Its sync puts the rule and the site
   back when either is gone, and `rc port open` refuses that port. Its `app_ready_check` proves the
   port closed from outside (`host_app_closed_outside`). Root never writes in the home of the user
   such an app runs as: that user writes there itself, from what root hands it on its input
   (`nodejs_as_node`, `host_user_as` in `lib/host-user.sh`), as `apps/ghrunner/` does for its runner.
4. **Published ports stay closed by the firewall.** Ports published by Docker stay closed until
   `rc port open`. A database or other service that an app uses internally publishes nothing, or only
   on `127.0.0.1`. An app that really needs a public port opens it in `app_expose` through the
   firewall's own apply, as Forgejo does with 2222 (`forgejo_open_ssh_port`), PostgreSQL with
   5432 (`postgresql_open_port`), MariaDB with 3306 (`mariadb_open_port`) and Valkey with 6379
   (`valkey_open_port`), and its README section says so.
5. **No secret in the repo or in a log.** Secrets are generated on the server in `app_prepare`
   (`openssl rand`) and kept in the 0600 `.env`. The admin password is read from the password file
   and reaches the app on stdin, from a 0600 file or in the environment of one `docker compose
   exec`, never on a command line, in a compose file, in the `.env` or in `log`. CI runs gitleaks
   over the repo.
6. **Pinned images with an update path through `rc update`.** Pick a tag that follows one major
   version (`2`, `34-apache`, `15-rootless`), never `latest`. `app_prepare` writes both lines of
   the image convention in `lib/images.sh`:
   ```text
   <NAME>_IMAGE=repo@sha256:<digest>   what compose runs, from resolve_image_digest
   <NAME>_IMAGE_REF=repo:tag           the tag rc update resolves again
   ```
   When the tag alone cannot keep the app on its major version, add `app_update_env`.
7. **A password rule with a generated fallback.** Check the app's own password rule on the exact
   bytes of the password file (`uk_password_ok`, `grafana_password_ok`). When the password breaks
   it, or the app refuses it, generate a strong one that meets the rule, save it to
   `/root/vps-apps-credentials.txt` (mode 0600: a line that says why, the login, and a `Password:`
   line) and use the saved one on every retry. The login message then points there.

## Run the checks locally, as CI does

CI (`.github/workflows/ci.yml`) runs on Ubuntu 24.04: `scripts/lint.sh` (shellcheck at style level,
and the executable bits in git), `bats tests/`, `scripts/check-compose.sh`,
`scripts/check-caddyfile.sh` and gitleaks.

On Linux, or in WSL on Windows:

```bash
sudo apt-get update
sudo apt-get install -y --no-install-recommends bats shellcheck jq
scripts/lint.sh
bats tests/
scripts/check-compose.sh     # needs docker compose
scripts/check-caddyfile.sh   # needs a running Docker; it pulls the proxy image
```

On Windows, clone the repo inside WSL's own file system (for example `~/vps-apps`), not under
`/mnt/c`: the tests check file modes, and `/mnt/c` does not keep them. Keep line endings LF.

gitleaks, the same release and checksum as CI (take both from `ci.yml` if they changed):

```bash
v=8.30.1
curl -sSfL -o /tmp/gitleaks.tar.gz "https://github.com/gitleaks/gitleaks/releases/download/v$v/gitleaks_${v}_linux_x64.tar.gz"
echo "551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb  /tmp/gitleaks.tar.gz" | sha256sum -c -
tar -xzf /tmp/gitleaks.tar.gz -C /tmp gitleaks
/tmp/gitleaks detect --no-git -v
```

With Docker only, the test runner image runs `bats tests/` and `scripts/lint.sh` on Ubuntu 24.04:

```bash
docker build -f tests/Dockerfile -t vps-apps-test . && docker run --rm vps-apps-test
```

## Releases and the first-boot recipe

`main` is where work lands. A release is a commit of `main` that the `stable` branch points at, and
`stable` is what new servers install.

1. Merge to `main` as usual, with CI green.
2. Run the smoke test (`tests/e2e/vps-smoke.sh`) on a fresh server with that `main` commit as
   `--version`, for the apps the change touches, and add the result to the run log.
3. Move `stable` forward to that commit, without a force push:
   ```bash
   git fetch origin
   git push origin <full commit sha>:refs/heads/stable
   ```
   The push is refused unless the commit comes after the one `stable` holds, which is the point.
   Every server created from then on installs it. Servers already running keep their code until
   they are [moved to newer code](README.md#move-a-server-to-newer-code).
4. To take a release back, revert the change on `main`, smoke-test the revert, and move `stable`
   forward to it the same way. `stable` never moves backwards.

The release branch is protected: only maintainers update it, no force pushes, no deletion.

### The recipe is a long-lived contract

The recipe text sits in the hosting panel and stays there for months, and servers created from
an older recipe run its bootstrap against today's code. So `recipe/recipe.sh.tmpl` and what it
hands over change only additively:

- The keys of `/etc/vps-apps/env` (`APP`, `MODE`, `VERSION`, `VA_IP`, `VA_HOST`, `ADMIN_EMAIL`) keep
  their names and meaning. A new key is optional, and a new bootstrap must still accept an env file
  without it.
- The `install.sh` arguments the bootstrap passes (`--app`, `--host`, `--ip`, `--password-file`,
  `--mode`, `--admin-email`) keep working as they are. New arguments are optional.
- `install.sh` keeps its exit codes: 0 done, 1 retry, 2 bad arguments, 3 the wrong OS.
- `VERSION` is `stable` or a 40 character commit, and both keep working.
- The bootstrap runs `lib/after-finish.sh` from the installed code, when it exists, after the
  password is shredded, with a timeout, and ignores its exit status. It writes
  `/var/lib/vps-apps/finished` (`ready`, `failed:<reason>` or `unknown`), which software on the server
  may wait for, so keep that file's name and format. Keep the script quick, local and safe to run
  twice.
- The status file is `/var/lib/vps-apps/public/.well-known/app-status`. Recipes rendered before it
  got that name write `rarecloud-app-status` in the same directory, and code from before it does
  too. While that old file exists it holds the latest value, because every writer writes it last:
  `set_status` (and the bootstrap) write it after the current file, and only while it exists. So
  every reader takes the old file first, by trying to read it and then the current one, with no look
  first (`status_read` in `lib/steps.sh`, the login message, the bootstrap's `current_status`, the
  proxy's `try_files`), and `status_migrate` renames it over the current one once nothing can write
  it again (the after-finish step, and `rc update`). Before that, it points the old bootstrap left on
  the server at the current name (the one line that names the file), so a start of its service by
  hand still finds `ready`. The proxy serves the status at both
  `/.well-known/app-status` and `/.well-known/rarecloud-app-status`, which hosting platforms poll:
  keep both paths.
- `tests/fixtures/` holds the exact text of a recipe that went into the panel (the docker one: the
  others differ only in `APP` and `MODE`), and `tests/recipe_contract.bats` runs its bootstrap
  against the current `install.sh`. A fixture stays while recipes rendered
  from it are in the panel; a change that breaks it needs a new recipe render and a panel update.

Put anything that can live in the downloaded code there, not in the recipe: the recipe only holds
what must exist before the code is downloaded. Change the recipe only when that is really needed,
and then say so in the pull request, so the panel's recipes are rendered again once the change is on
`stable`.

### Render a recipe

```bash
bin/render-recipe --app docker > docker-recipe.sh
bin/render-recipe --app n8n --mode starter > n8n-starter-recipe.sh
bin/render-recipe --app n8n --mode pro > n8n-pro-recipe.sh
```

The output is the same for every release, so the panel needs one recipe per app (two for n8n),
rendered again only when the recipe changes. `--version <full commit sha>` pins one commit instead,
which is what the smoke test does. The panel fills in `{{vps_hostname}}`, `{{root_pass}}` and
`{{username}}` when it creates the server.

## Commits and pull requests

- **Small and focused.** One app, one fix or one improvement per pull request. Unrelated cleanups go
  in a pull request of their own.
- **Tests first.** A change in behavior comes with the test that fails without it.
- **Commit messages** follow the style in `git log`: a type and a scope, then what changes, in plain
  words: `feat(uptimekuma): ...`, `fix(rc): ...`, `docs(readme): ...`, `test(e2e): ...`.
- **The pull request description** says why (the problem, and who has it), what changed, which
  tests you ran with their counts, the smoke test result or why it did not run, and anything you
  are unsure about. The pull request template has a short checklist.
- Write English, in plain words, in code comments, docs and messages alike.

## Credit

Add yourself to the **Contributors** section of the [README](README.md#contributors) in the same
pull request: your name, a link to your GitHub profile, a link to your company's or your own website if you
want one, and what you contributed, in one line. Every
kind of contribution counts: code, docs, tests, reviews and security reports. Add yourself once, and
update your line on later pull requests. We may edit or remove a link that does not point to your
own site or company. If you reported a security problem privately, we add you once the fix is out,
if you want to be named.

## License

vps-apps is MIT licensed. What you contribute is shared under the same license.
