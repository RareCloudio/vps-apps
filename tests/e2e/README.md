# End-to-end smoke test

`vps-smoke.sh` tests the installer on a real, fresh Ubuntu 24.04 VPS. It never creates or deletes a
server: you create the VPS, run the script, and delete the VPS.

Needs `bash`, `curl`, `jq` and an OpenSSH client on the machine that runs it (on Windows: Git Bash and
`C:\Windows\System32\OpenSSH\ssh.exe`, found automatically; set `E2E_SSH` to use another client).

## Run

```bash
tests/e2e/vps-smoke.sh --ssh-key <private key> --ip <ipv4> \
  --app <docker|n8n|nextcloud|forgejo|wordpress|uptimekuma|grafana|openwebui|qdrant|postgresql|mariadb|valkey|nodejs|python|ghrunner|glrunner|coolify> [--mode starter|pro] \
  --version <40-char commit> --password-file <file> [--root-password-file <file>] [--checks 1,2,3] \
  [--expect-pw-auth yes|no|auto] [--probe-host <ipv4>]
```

- The VPS has only the test key (and the root password set at creation). The script logs in as root with
  that key.
- `--version` must already be pushed to GitHub: the script first checks that
  `https://codeload.github.com/RareCloudio/vps-apps/tar.gz/<sha>` answers 200.
- `--password-file` holds the root password. One trailing newline is removed, as the recipe removes the one
  its heredoc adds, so a file saved by an editor works; any other byte is sent as it is (write it with
  `printf %s` to be sure).
  A good test password is `PW=$'Ab1$"\x60\x27\\ x'`. The script substitutes it into the recipe exactly as
  Virtualizor does and never prints it. The rendered recipe is written only to a private temp dir that is
  removed on exit, and the script refuses to run on a VPS where `/etc/vps-apps` already exists. The login
  checks send it in a curl config on stdin (`curl -K -`), have curl read it from a file in that temp dir,
  or send it over ssh stdin, so it is never on a command line.
- `--root-password-file` holds the test server's root password, the one it was created with. The server
  page of ghrunner, glrunner, qdrant, postgresql, mariadb and valkey takes it (checks 19, 20, 22, 23, 25 and 26), and without the option those
  checks fail and say so. It is read like `--password-file` (one trailing newline removed), copied into
  the same private temp dir, read by curl from there and sent to the server only on ssh stdin. When the
  provider set the root password to the order password, pass the same file twice.
- When an app refused the password and generated one, its login check logs in with the generated password
  from `/root/vps-apps-credentials.txt` and the PASS line says so.
- The host name is `<ip-with-dashes>.sslip.io`. sslip.io is not on the Public Suffix List, so every run
  spends from Let's Encrypt's shared per-domain limit. Keep the runs few.
- Output: one `PASS <n> <name>` or `FAIL <n> <name>: <reason>` line per check on stdout (a PASS may carry
  notes in parentheses, for example when IPv6 was not tested). Progress goes to stderr. Exit 0 only when
  every selected check passed.

## IPv6 and `--probe-host`

The reachability probes of check 5 normally run from the machine that runs the script. If that machine
has no IPv6, the IPv6 half is skipped and the PASS line says `(IPv6 NOT TESTED ...)` in capitals.

`--probe-host <ipv4>` names a second server you own, reachable with the same `--ssh-key`, with its own
global IPv6 address. The probes then run from it over ssh, to the target's IPv4 and to its global
IPv6 address. With `--probe-host`, IPv6 is required: check 5 FAILs if either server lacks it. If the probe
host stops answering over ssh, the probe FAILs instead of reading it as "closed".

Check 5 proves IPv6 for the boot the install ran in only. Some hosting panels write the server's netplan
file again before every boot, with an IPv6 gateway outside the server's prefix and without the on-link
flag it needs, and the installer's boot unit `vps-apps-ipv6-onlink.service` puts the flag back. The script
does not test that: after a run on such a server, restart it from the panel, then check by hand that the
panel's netplan file has `on-link: true` again, `ping -6 -c1 2606:4700:4700::1111` answers,
`journalctl -b -u vps-apps-ipv6-onlink` shows the fix, and `systemd-analyze` reports a boot of seconds,
not two minutes.

## Checks

| # | name | what it proves |
|---|------|----------------|
| 1 | install | the rendered recipe runs as root with the nasty password; the timer is armed; the password file is byte-exact |
| 2 | status | `/.well-known/rarecloud-app-status` reads `installing`, then `ready`; `/.well-known/app-status` reads `ready` too; the install log has the pending updates line (how many were installed and how long it took, none pending, or a warning, which passes) and the PASS note quotes it |
| 3 | https | `https://<ip-dashed>.sslip.io/` answers with a valid certificate; for Nextcloud, Forgejo, WordPress, Uptime Kuma, Grafana, Open WebUI, Qdrant, Node.js and Python the app's health page says it is up (below); for ghrunner, glrunner, PostgreSQL, MariaDB and Valkey the page sends a visitor without a session to its login form (303 to `/login`, or to `/_server/login` on PostgreSQL, MariaDB and Valkey), and its health page answers |
| 4 | n8n | n8n and its workers have `GENERIC_TIMEZONE=UTC` and `TZ=UTC`; in pro mode, Valkey answers `NOAUTH` without its password and `PONG` with it, the password is on no command line in `ps`, and both workers are healthy, each with an n8n folder of its own and none on n8n's volume; `/rest/settings` says `personalizationSurveyEnabled` false; login as `e2e-owner@<ip-dashed>.sslip.io` (the email the script puts in `{{username}}`), API key, webhook workflow runs, password change, reboot, `rc update`, login each time (n8n only) |
| 5 | docker | whoami over HTTPS, and `rc status` lists it; the landing page's compose example has `restart: unless-stopped`; postgres on 5432 closed, `rc port open`, restarts of docker and `vps-apps-nft`, `rc port close`, on IPv4 and IPv6 (docker only). Port 22 is probed first as a positive control |
| 6 | resume | install killed after `app_up_setup`, the timer resumes it, same `.env` checksum (fresh OS only) |
| 7 | domain | `rc domain add app.<ip-dashed>.sslip.io` serves the app there; n8n URL variables move to the new name and the first name keeps serving. Nextcloud, Forgejo, Uptime Kuma, Grafana, Open WebUI, Qdrant, PostgreSQL, MariaDB, Valkey, ghrunner and glrunner: the health page answers on the new name (the runner page and the server page of Qdrant, PostgreSQL, MariaDB and Valkey send a visitor without a session to the login on the new name too), the `.env` and the container's caddy label list both names (Grafana's Loki container too), Forgejo's URL variables, Grafana's root URL and Nextcloud's `overwrite.cli.url` move to the new name, Nextcloud trusts both, Open WebUI's CORS origins list both, PostgreSQL's, MariaDB's and Valkey's certificates still name the server's own name and not the new one, and the first name keeps serving. Node.js: the starter answers on the new name, the proxy's site block in `/etc/vps-apps/caddy/Caddyfile` names both, and the first name keeps serving. Docker, WordPress and Coolify: the designed refusal (Coolify's names the dashboard, where its domains are set), and the first name keeps serving |
| 8 | hub-64 | records the VPS IPv6 /64; the image pull count and Docker Hub rate limit headers are taken the moment the install is ready (before any restart), or reported as unreliable when that moment was not seen in this run |
| 9 | timer | three minutes after ready: still ready, timer inactive and disabled, password file gone |
| 10 | docker-info | `docker info` works with the `daemon.json` (firewall-backend iptables) |
| 11 | nft-reboot | `nft -c` passes; no "ordering cycle" in the journal after a reboot; firewall back after boot |
| 12 | rc-port | `rc port open 5432`, `open 6000`, `close 5432`: DOCKER-USER has no 5432 rule and no duplicates. On PostgreSQL, where 5432 is the app's port, the same with 5433, and 5432 is still in `/etc/vps-apps/open-ports` at the end. On MariaDB, 3306 is still in `/etc/vps-apps/open-ports` at the end, and on Valkey 6379 |
| 13 | ssh | checks the configuration only: sshd listens on 22, `PasswordAuthentication` and `PermitRootLogin` match the keys in `authorized_keys`, the test key is still there (it does not try a password login) |
| 14 | nextcloud | a WebDAV `PROPFIND` on `/remote.php/dav/files/admin/` as `admin` answers 207, and 401 with a wrong password; through `rc occ`, Calendar and Contacts are enabled, the admin's email is the install email, and `occ setupchecks` has no missing index or mimetype migration (other warnings are noted) (nextcloud only) |
| 15 | forgejo | `forgejo admin user list --admin` lists `gitadmin` as active; `GET /api/v1/user` with `gitadmin`'s password answers 401 and the container runs with `ENABLE_BASIC_AUTHENTICATION=false`; Forgejo's `app.ini` has `LFS_START_SERVER = true` and a 43-character `LFS_JWT_SECRET`; `/user/login` shows the image captcha, and a sign-in with the right password and no captcha answers "The CAPTCHA code is incorrect."; `/user/sign_up` says "Registration is disabled"; `ssh-keyscan -p 2222` gets a host key (forgejo only) |
| 16 | wordpress | a `wp-login.php` login as `admin` gives a 302 to `/wp-admin/` and a `wordpress_logged_in_` cookie; `/wp-admin/install.php` says "Already Installed"; `?action=register` redirects to `registration=disabled`; `/sample-page/` is the sample page (its canonical link is itself) and `permalink_structure` is `/%postname%/`; no plugin or theme is inactive; `admin` cannot use the theme and plugin file editors but can install plugins; a POST to `/xmlrpc.php` and `/xmlrpc.php/x` answers 403; four wrong passwords from the PC answer WordPress's form (200), a subscriber made for the test then logs in from the PC (a 302 into `/wp-admin/`), the fifth wrong password still answers 200 and the sixth 429, so the subscriber's login did not reset the count; the subscriber and the right password answer 429 too, also with a forged `X-Forwarded-For` and `X-Real-IP`, while a wrong password from the VPS's own address still answers 200; then, whatever happened before, `wp transient delete --all` lifts the lock and `wp user delete` removes the subscriber, and the right password gives the 302 again (wordpress only) |
| 17 | uptimekuma | `admin.js` run in the app container over `https://<ip-dashed>.sslip.io`: `need-setup` prints `false` and `login` as `admin` succeeds (uptimekuma only) |
| 18 | grafana | `/login` is Grafana's page; `GET /api/user` as `admin` is the server admin; `POST /api/user/signup` answers 401 "User signup is disabled" and `/api/org/` 401 without a login; the Prometheus, Loki and Tempo data sources report `OK`; `up{job="node"}` is 1 and node-exporter counts the VPS's own default interface; a push to `/loki/api/v1/push` answers 401 without and with a wrong credential, 204 with the generated one from `/root/vps-apps-credentials.txt`, and the line comes back through Grafana; the Loki container runs with `LOKI_INGESTION_RATE_MB=0.25` and `-config.expand-env=true`; Loki's query paths answer no Loki data, with or without the push credential; a span pushed to `/v1/traces` answers 401 without a credential, with a wrong password and with the Loki password, 200 with the generated Tempo one, and comes back by its trace ID through Grafana's Tempo data source; the Tempo container runs with `TEMPO_INGESTION_RATE_BYTES=250000` and `-config.expand-env=true`; Tempo's query paths answer no Tempo data without a credential, and `/v1/metrics`, `/v1/logs` and the OTLP gRPC path take nothing; five wrong logins from the VPS (new usernames each, through the proxy) answer "Invalid username or password", the sixth "Login temporarily blocked", also with a forged `X-Real-IP` and `X-Forwarded-For`, and `admin` still logs in from the PC (a rerun within 5 minutes finds the VPS's address still locked, so the block can come sooner: it passes, and the PASS line says so); 3000, 3100, 3200, 4317, 4318, 9090, 9091 and 9100 are closed from outside and listen on loopback only (grafana only) |
| 19 | ghrunner | the server page's login (below); then the GitHub Actions runner page with its status and the session's CSRF value; a form without the CSRF value, or with another `Origin`, answers 403, and a personal access token 400 with the page's message, never echoed, none of them leaving a request in the inbox; on the server the register path unit is enabled and active, `/run` is a tmpfs with the inbox `vps-apps-page` 0700 and the work directory root 0700, the page container is read-only, runs as `vps-apps-page`, has no Docker socket and publishes no port; `ghrunner` is in the docker group, `Runner.Listener --version` is 2.x, and the runner's unit is enabled only once registered. With `E2E_RUNNER_URL` and `E2E_RUNNER_TOKEN_FILE`, it then registers from the page, the page shows the runner registered, and the token is in no line of the register unit's journal (ghrunner only) |
| 20 | glrunner | the same page checks for the GitLab Runner page (a `glpat-` token is the refused personal token), and the `gitlab-runner` container runs, publishes no port and answers `gitlab-runner --version`; the same optional registration (glrunner only) |
| 21 | openwebui | `/api/config` offers no onboarding and says sign-up is off; `POST /api/v1/auths/signup` answers 403 (with an address that is not one, so it never makes an account); `POST /api/v1/auths/signin` as `e2e-owner@<ip-dashed>.sslip.io` gives an admin session, `GET /api/v1/auths/` with it names the admin, `/ollama/config` and `/openai/config` say both connections are off, and a wrong password answers 400; a websocket handshake on `/ws/socket.io/` upgrades (101) with the server's own `Origin` and not with a foreign one; 8080 is closed from outside and listens on loopback only (openwebui only) |
| 22 | qdrant | `GET /collections` answers 401 without a key, with a wrong one and with the install password; with the generated key from `/root/vps-apps-credentials.txt` it answers, and a test collection `vps-smoke` is made, read and dropped; `/dashboard/` loads without a key; `GET /` as a browser navigation (`Sec-Fetch-Mode: navigate`) is a 302 to `/_server/` with `Vary: Sec-Fetch-Mode`, and without it Qdrant's version, also with `Accept: application/json` and with Java's default `Accept` header, which names `text/html`; the server page's login (below); logged in, `/_server/` shows the key in force once, the REST address and examples that read `$QDRANT_API_KEY`; "Make a new API key" asks to confirm (a form from another `Origin` answers 403), then the page shows the new key in force, the old key answers 401 and the new one 200, and the credentials file holds the new one; 6333, 6334 and 8080 are closed from outside and nothing listens on 6333 or 6334 beyond loopback (qdrant only) |
| 23 | postgresql | `GET /` is a 302 to `/_server/`; the server page's login (below); logged in, `/_server/` shows the host (the server's own name), port 5432, database `app`, user `admin` and a generated password (64 hex characters, not the install password, the same as in `/root/vps-apps-credentials.txt`, compared by its SHA-256), twice (on its own and in the connection string) and in no example; the connection string has `sslmode=verify-full&sslrootcert=system`, no TLS mode that skips the check is offered, and the Node.js example reads `process.env.PGPASSWORD`. Then psql (below): `admin` with that password over TLS with `sslmode=verify-full` is `admin`, over TLS 1.2 or newer, on PostgreSQL 18, `SELECT extname FROM pg_extension` lists `vector` and a pgvector distance is right; `sslmode=disable` is refused with the hba rules' "no encryption" before any password; `postgres` over TLS is refused by the hba rules; a wrong password answers "password authentication failed". "Make a new password" asks to confirm (a form from another `Origin` answers 403), then the page shows the new password in force: it logs in the same way, the old one answers "password authentication failed", and the credentials file holds the new one. On the server, `rc status` shows `TLS certificate: valid until <date>`, 5432 is in `/etc/vps-apps/open-ports`, the credentials file is root 0600, and neither password is in the journals of the new-password, boot check and certificate units, the PostgreSQL and page containers' logs or the install log; 5432 answers from outside (postgresql only) |
| 24 | coolify | `GET /login` on `https://<ip-dashed>.sslip.io` is Coolify's login form; `/register` is a 302 to `/login` and a `POST /register` (with an address that is not one, so it never makes an account) answers 403; a wrong password is sent back to `/login`; the owner email `e2e-owner@<ip-dashed>.sslip.io` with the install password (or the generated one from `/root/vps-apps-credentials.txt`, which the PASS line then names) logs in through HTTPS and the dashboard answers 200 (or, after the first login, sends the owner to Coolify's onboarding page, which answers 200); 22 answers and 8000, 6001, 6002 and 8080 are closed from outside, on IPv4 and on IPv6 when it can be tested; neither password is in the install log, the files under `/opt/vps-apps-data/coolify`, Coolify's `.env*`, `installation-*.log` and `upgrade-*.log` in `/data/coolify/source`, or `docker logs coolify`; a generated `/root/vps-apps-credentials.txt` is root 0600; every line in `/root/.ssh/authorized_keys` with Coolify's key (found by its key data, the localhost server's key as Coolify names it) carries the `from=` list and the no-forwarding options, and Coolify still runs a command on the server over SSH (`instant_remote_process`); `/etc/docker/daemon.json` has the two address pools, Coolify's network is inside them, and `DOCKER-USER` has its drop rule (in `ip6tables` too when `/etc/vps-apps/docker-user.v6` exists); `coolify-proxy` and the status server run and the base proxy does not; `rc status` names Coolify's version and containers; then `rc restart` and `rc update` each run, and after each `coolify-proxy` and the status server still run, the base proxy stays stopped and the owner's HTTPS login opens the dashboard (coolify only) |
| 25 | mariadb | `GET /` is a 302 to `/_server/`; the server page's login (below); logged in, `/_server/` shows the host (the server's own name), port 3306, database `app`, user `admin` and a generated password (64 hex characters, not the install password, the same as in `/root/vps-apps-credentials.txt`, compared by its SHA-256), twice (on its own and in the connection string) and in no example; the connection string has `ssl-mode=VERIFY_IDENTITY`, the `mariadb` example `--ssl-verify-server-cert --ssl-ca=`, the Node.js example `verifyIdentity: true` and `process.env.MYSQL_PWD`, and no TLS setting that skips a check is offered. Then the mariadb client (below): `admin` with that password over TLS, the certificate verified for the name, is `admin@%`, over TLS 1.2 or newer, on MariaDB 12.3; without TLS (`--skip-ssl`) it is refused with error 3159 (insecure transport) both without a password and with the right one; `root` over TLS answers "Access denied"; a wrong password answers "Access denied"; `CREATE USER` as `admin` answers error 1227; a `GRANT` as `admin` on the wildcard `%` or on `mysql` answers error 1044; on `performance_schema`, `SELECT`, `UPDATE`, `DELETE` and `DROP TABLE` as `admin` answer error 1142 and `DROP DATABASE` error 1044. "Make a new password" asks to confirm (a form from another `Origin` answers 403), then the page shows the new password in force: it logs in the same way, the old one answers "Access denied", and the credentials file holds the new one. On the server, `rc status` shows `TLS certificate: valid until <date>`, 3306 is in `/etc/vps-apps/open-ports`, the credentials file is root 0600, the root check's plugin test reads three probe accounts it makes and drops right (one plugin after `ALTER USER`, two plugins, three plugins), `rc mariadb` shows `root@localhost` by `unix_socket` alone as the only root account, and neither password is in the journals of the new-password, boot check and certificate units, the MariaDB and page containers' logs or the install log; 3306 answers from outside (mariadb only) |
| 26 | valkey | `GET /` is a 302 to `/_server/`; the server page's login (below); logged in, `/_server/` shows the host (the server's own name), port 6379, user `app` and a generated password (64 hex characters, not the install password, the same as in `/root/vps-apps-credentials.txt`, compared by its SHA-256), twice (on its own and in the `rediss://app:...@<host>:6379` URL) and in no example; no `redis://` URL is offered; the `valkey-cli` example uses `--tls ... --user app`, the Node.js examples `servername` and `process.env.VALKEY_PASSWORD`, the Python one `ssl_check_hostname=True`. Then valkey-cli (below): `openssl s_client -verify_hostname` proves the certificate on 6379 is for the server's name; `app` with that password over TLS answers `INFO server` with `valkey_version:9.`; without TLS the connection is reset, closed by the server or ends in an I/O error (refused or timed out does not count), with no password and with a throwaway one, never a real password in clear text; a client that does not log in gets `NOAUTH`, the `default` user and a wrong password `WRONGPASS`; `CONFIG SET`, `ACL LIST`, `CLIENT PAUSE`, `SCRIPT DEBUG`, `REPLICAOF` and `MODULE LIST` as `app` answer `NOPERM`; an `EVAL` sets and reads a key, which `rc restart` keeps, and the root password logs in to the page again, since `rc restart` ends the page's sessions. "Make a new password" asks to confirm (a form from another `Origin` answers 403), then the page shows the new password in force with its TLS check passed: it logs in the same way, the old one answers `WRONGPASS`, and the credentials file holds the new one. On the server, `rc status` shows `TLS certificate: valid until <date>` and the memory limit with `noeviction`, 6379 is in `/etc/vps-apps/open-ports`, the credentials file is root 0600, `rc valkey PING` answers `PONG` and `rc valkey CONFIG SET ...` exits non-zero, and neither password is in the journals of the new-password, boot check and certificate units, the Valkey and page containers' logs or the install log; 6379 answers from outside (valkey only) |
| 27 | nodejs | The starter page on `https://<ip-dashed>.sslip.io/` and 3000 closed from this machine, over IPv4 and over IPv6 when it can be reached (as in check 5); on the server: `node --version` on the major in `apps/nodejs/app.sh`, recorded in the app's `.env`, the NodeSource source `signed-by` its keyring and nodejs installed from it, PM2 at the pinned version, git installed, `nodejs` the only candidate of that major for apt, `node` with a locked password, in no group with rights over the server (sudo, docker, lxd, shadow, disk, adm, kvm, libvirt and the like) and no sudo rule (asked in the C locale), root's `authorized_keys` copied (0600, owned by node), every file in `/home/node` owned by node, `~/ecosystem.config.cjs` (0644, node's) running `npm start` and none in `~/app`, PM2's unit with `LimitNOFILE=65536` (in force) and `LimitCORE=0`, PM2's logs rotated as node (`logrotate -d` takes the file), `pm2-node.service` active and enabled, the PM2 daemon running as node inside that unit with the version check off and no PM2 daemon as root, the sync timer active, the app answering on 127.0.0.1:3000, one input rule on 3000 and it names the web network's bridge and subnet (the record read as data, never sourced), a container on the `web` network reaching the gateway on 3000 and one on Docker's default network not reaching its gateway. Then as `node` over SSH with the same key, in a login shell (whose `PM2_DISABLE_VERSION_CHECK` is `true`): a git repository on the server, the guide's first deploy word for word (`cd && rm -rf ~/app && git clone <repository> ~/app && cd ~/app && npm ci && npm run build --if-present && pm2 startOrReload ~/ecosystem.config.cjs --update-env && pm2 save`), the new page over HTTPS, then the guide's update word for word (`cd ~/app && git pull && npm ci && npm run build --if-present && pm2 reload ~/ecosystem.config.cjs --update-env && pm2 save`) and its page. `rc status` shows Node.js, PM2 and the app online, `rc logs` the app's output, `rc restart` passes; with `pm2-node.service` stopped and PM2 started by `node` itself (`pm2 resurrect`), `rc status` says PM2 runs outside the unit and shows the app online, and leaves it as it is (the unit still inactive, the same daemon running); then `rc restart` passes, and afterwards the one PM2 daemon is the unit's, in its cgroup, and the page is served; `rc update` passes and leaves every file in `/home/node/app` as it was; after `systemctl restart docker` and after a reboot the deployed page is served and 3000 stays closed, and the PM2 daemon runs as node (nodejs only) |
| 28 | python | The starter page on `https://<ip-dashed>.sslip.io/` and 8000 closed from this machine, over IPv4 and over IPv6 when it can be reached (as in check 5); on the server: `uv --version` at the version pinned in `apps/python/app.sh`, `/usr/local/bin/uv` and `uvx` root's and 0755, Ubuntu's `python3` still its own 3.12, the app's `.venv` on the starter's Python line (`.python-version`), git installed, `python` a regular user (uid from 1000) with a locked password, `x` in its `/etc/passwd` password field and a home of its own (its uid's, no group or world write), in no group with rights over the server (sudo, docker, lxd, incus-admin, shadow, disk, adm, kvm, libvirt, systemd-journal and the like) and no sudo rule (asked in the C locale), root's `authorized_keys` copied (0600, owned by python), every file in `/home/python` owned by python, `~/start.sh` 0700 python's, `app.service` active and enabled and run as python with `NoNewPrivileges`, `PrivateTmp`, `ProtectSystem=strict`, `ProtectHome=tmpfs`, `RestrictSUIDSGID`, `LimitNOFILE=65536` and `LimitCORE=0` in force, the app seeing only `/home/python` in `/home`, an empty `/root` and a read-only `/etc` (`nsenter` into its mount namespace), the polkit rule root's and 0644, `/etc/uv/uv.toml` root's, 0644 and `python-preference = "only-managed"`, `PYTHONUNBUFFERED=1` in `app.service`'s environment, a journal file of python's own (`user-<uid>.journal`), the sync timer active, the app answering on 127.0.0.1:8000, one input rule on 8000 and it names the web network's bridge and subnet (the record read as data, never sourced), a container on the `web` network reaching the gateway on 8000 and one on Docker's default network not reaching its gateway. Then as `python` over SSH with the same key, in a login shell: `uv python find 3.12` never Ubuntu's `/usr/bin/python3.12`; a bare git repository on the server made with `-b main` and checked to have its branch at HEAD, with a second FastAPI app; the guide's first deploy word for word (`cd && rm -rf ~/app && git clone <repository> ~/app && cd ~/app && uv sync --frozen && systemctl restart app`), its status checked (an `&&` chain hides a failure from `set -e`), then `~/app/uv.lock` and the pushed commit in `~/app/main.py`, its page over HTTPS; the app's `/forwarded` answer over HTTPS, `https` as its scheme and a client address outside the web network's subnet (the proxy's `X-Forwarded-Proto` and `X-Forwarded-For` trusted); the guide's update word for word (`cd ~/app && git pull && uv sync --frozen && systemctl restart app`), checked the same way, and its page; then the repository moved to a `requirements.txt`, the guide's deploy with `uv venv --allow-existing && uv pip install -r requirements.txt` in place of `uv sync --frozen`, its commands run a second time on the `.venv` they made, and its update (`cd ~/app && git pull && uv pip install -r requirements.txt && systemctl restart app`), each checked and its page served; `journalctl -u app` as python shows the app's output, and python's `systemctl restart cron.service` and `systemctl kill app.service` are refused (cron not restarted). `rc status` shows the app's Python, uv and `app.service` running, `rc logs` the app's output, `rc restart` passes; `rc update` passes and leaves `/home/python/app` (its `.venv`'s packages included) and `~/start.sh` as they were; after `systemctl restart docker` and after a reboot the deployed page is served, 8000 stays closed, and `app.service` runs as python (python only) |

Check 23's psql runs in a one-off container of the PostgreSQL image the server's `.env` pins (it has no CA
bundle of its own, so one is mounted). When Docker answers on the machine that runs the script, it runs
there and connects over the internet, as a customer's client does, verifying the certificate with that
machine's CA bundle (`/etc/ssl/certs/ca-certificates.crt` and the other usual places on Linux and macOS,
Git for Windows' own bundle in Git Bash, or the file `E2E_CA_BUNDLE` names). Otherwise it runs on the
server over ssh, on the host network, with the server's CA bundle: the second best, since that path does
not cross the firewall, so the check then also probes 5432 from outside. `E2E_PSQL=runner` or
`E2E_PSQL=server` picks one. The PASS line says which ran. The database password reaches psql as
`PGPASSWORD`, which docker gets by name only: from the script's environment, or read on the server from
ssh stdin. It is on no command line.

Check 25's mariadb client runs the same way, in a one-off container of the MariaDB image the server's
`.env` pins, with the CA bundle mounted and `--add-host` pointing the server's name at its address;
`E2E_MARIADB=runner` or `E2E_MARIADB=server` picks where. The password reaches the client as `MYSQL_PWD`,
by name only, as above.

Check 26's valkey-cli runs the same way, in a one-off container of the Valkey image the server's `.env`
pins, under `timeout`, with the CA bundle mounted and `--add-host` pointing the server's name at its
address; `E2E_VALKEY=runner` or `E2E_VALKEY=server` picks where. valkey-cli checks the certificate's
chain and not its name, so `openssl s_client -verify_hostname` checks the name first (here, or on the
server when valkey-cli runs there). The password reaches valkey-cli as `REDISCLI_AUTH`, by name only.

The server page's login, in checks 19, 20, 22, 23, 25 and 26. It first restarts `vps-apps-auth`, so a run cut off while
this address was locked does not fail the next one at its first login. Without a session the page (`/` on
the runners, `/_server/` on Qdrant, PostgreSQL, MariaDB and Valkey) answers a 303 to its login form; a wrong password, sent over IPv4,
answers 401, and `journalctl -u vps-apps-auth` names this machine's public IPv4 address for it (the address
the server sees the SSH connection come from), so the page counts the visitor's own address and not the
proxy's; the root password from `--root-password-file` logs in with a session cookie; five more wrong passwords answer 429, and then
the root password too, until `systemctl restart vps-apps-auth` over SSH lifts the lock and it logs in
again. On the server: `vps-apps-auth.socket` is enabled and active, `/run/vps-apps-auth` is
`root:vps-apps-page` 0750 and its socket `vps-apps-auth:vps-apps-page` 0660, the service runs as
`vps-apps-auth` with no capabilities, no new privileges and no network device but `lo`, that user is not in
the `shadow` group for good, the page user reads neither `/etc/shadow` nor the install password's hash,
the page container mounts the socket directory read-only and publishes no port, the root password is in no
line of the password check's journal or the page's log, and 8080 is closed from outside.

The health page of check 3 and check 7: Nextcloud `/status.php` with `installed` true, Forgejo
`/api/healthz` with `status` pass, WordPress `/?rest_route=/` with `home` `https://<ip-dashed>.sslip.io`,
Uptime Kuma `/api/entry-page` with `type` entryPage (its `/` only redirects), Grafana `/api/health` with `database` ok,
Open WebUI `/health` with `status` true, Qdrant `/healthz` answering "healthz check passed" (it needs no key),
ghrunner and glrunner `/healthz` and PostgreSQL, MariaDB and Valkey `/_server/healthz` answering `ok`, without a login, and
Coolify's `/api/health` answering `OK`, the Node.js starter's `/` with "Your Node.js server is ready", and the Python starter's `/` with "Your Python server is ready".

Default checks: docker `1 2 3 5 7 8 9 10 11 12 13`, n8n `1 2 3 4 7 8 9 10 11 12 13`, and for nextcloud,
forgejo, wordpress, uptimekuma, grafana, openwebui, qdrant, postgresql, mariadb, valkey, nodejs, python, ghrunner, glrunner and coolify `1 2 3`, the app's own check
(14 to 28), then `7 8 9 10 11 12 13`. Check 6 installs by itself, so it is never a default and cannot be combined with check 1.
Checks run in this order whatever the order of `--checks`: 1 6 2 3 4 5 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 7 8 10 12 13 9 11.

Checks 19 and 20 register the runner with GitHub or GitLab only when both `E2E_RUNNER_URL` (the repository
or organization address, or the GitLab address) and `E2E_RUNNER_TOKEN_FILE` (a file holding a fresh
registration token, or a `glrt-` runner authentication token) are set; the PASS line says which. The token
reaches the page only through curl reading that file, and the server only on ssh stdin. Remove the runner
from that repository or GitLab project when the run is done.

Check 4 runs `rc update` while n8n's `stable` tag is on the major version the VPS runs. Holding n8n on that
major when `stable` moves to a new one is covered by the bats tests only.

Check 13 derives the expected `PasswordAuthentication` from the VPS: `no` when `authorized_keys` holds a
usable plain key (the installer's rule), else `yes`. A VPS that carries only the test key therefore expects
`no`. Pass `--expect-pw-auth yes|no` to override. On Coolify, the key Coolify's installer adds carries
`from=` and other options, so it is not a plain key and does not change what check 13 expects.

## The four runs

The first three each start on a freshly reinstalled OS; the fourth too.

```bash
V=<sha40>
K=<private key>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app docker --version $V --password-file <pwfile> --probe-host <other-vps-ipv4>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app n8n --mode starter --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app n8n --mode pro --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app docker --version $V --password-file <pwfile> --checks 6,3,9
```

Each of the other apps gets one run of its own, also on a freshly reinstalled OS:

```bash
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app nextcloud --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app forgejo --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app wordpress --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app uptimekuma --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app grafana --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app openwebui --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app qdrant --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app postgresql --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app mariadb --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app valkey --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app nodejs --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app python --version $V --password-file <pwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app ghrunner --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app glrunner --version $V --password-file <pwfile> --root-password-file <rootpwfile>
tests/e2e/vps-smoke.sh --ssh-key $K --ip <ip> --app coolify --version $V --password-file <pwfile>
```

Coolify needs a server with at least 2 vCPU, 2 GB of RAM and 30 GB of disk.

To register the runner as well, set `E2E_RUNNER_URL` and `E2E_RUNNER_TOKEN_FILE` for those two runs.

## A package upgrade during the install

`needrestart-repro.md` runs, by hand next to a smoke run, a package upgrade from another process while
the installer runs, and says what to check afterwards: needrestart never restarts the installer, and
the install finishes in normal time.

## Run log

| date | commit | app/mode | where tested | result |
|------|--------|----------|--------------|--------|
| 2026-11-27 | 0fdfd61 | docker, n8n starter | 2 x VPS, 2 GB | first live runs: docker 8/11, n8n starter 9/11; found the proxy readiness bug (fixed in efba2c7) and script defects (fixed in 463f968); IPv6 untestable (the server's IPv6 route had no on-link flag) |
| 2026-11-27 | 8c764df | docker | a VPS in a second location, 2 GB, probe host in the same location | 11/11 (check 5 re-run alone after the probe host's own reboot; IPv4 and IPv6 probed, IPv6 route added by hand on both VPS, whose IPv6 route had no on-link flag) |
| 2026-11-27 | 8c764df | n8n starter | a VPS in a second location, 4 GB | 11/11 |
| 2026-11-27 | 8c764df | n8n pro | a VPS in a second location, 8 GB | 11/11 |
| 2026-11-27 | 8c764df | docker, resume (checks 6, 3, 9) | a VPS in a second location, 2 GB | 3/3 |
| 2026-11-28 | 259e19f | docker, needrestart repro (checks 1, 2, 3) | a VPS in a second location, 1 vCPU / 1 GB | 3/3. A minute into the install, `apt-get install --reinstall libc6` from a separate unit ran needrestart: `vps-apps-install.service` was only under "Service restarts being deferred" (16 other services were restarted), the installer started once and finished once (attempts 1), and the install took 93 seconds |
| 2026-11-28 | 4061f19 | openwebui | a VPS, 2 vCPU / 2 GB / 40 GB | 11/11, then `rc update` ran clean (same release line, about 1.1 GB of memory in use) |
| 2026-11-28 | 4061f19 | qdrant | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11, then `rc update` ran clean and read the running version (same release line, about 430 MB of memory in use) |
| 2026-11-29 | 58f8d3e | wordpress | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11. Check 16: the sixth wrong password answered 429, a subscriber's login did not clear the count, a forged address header did not escape the lock |
| 2026-11-29 | 58f8d3e | wordpress, moved from the previous release with `rc update` | a VPS, 1 vCPU / 1 GB / 25 GB | `rc update` ran clean, the plugin is a regular file in `mu-plugins`, five wrong passwords answered 200 and the sixth 429, the site stayed up |
| 2026-11-29 | 58f8d3e | forgejo | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11 |
| 2026-11-29 | 58f8d3e | grafana | a VPS, 2 vCPU / 4 GB / 40 GB | 10/11: check 18 failed because the check itself sent six refused basic-auth requests from the tester's address, which Grafana rightly locked. With the check sending two, check 18 passed, and passed again on a rerun inside the 5 minute window |
| 2026-11-29 | f50287f | n8n pro | a VPS, 4 vCPU / 4 GB / 40 GB | 11/11 |
| 2026-11-29 | f50287f | n8n starter | a VPS, 2 vCPU / 2 GB / 25 GB | 11/11 |
| 2026-11-29 | f50287f | docker | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11 |
| 2026-11-29 | f50287f | nextcloud | a VPS, 2 vCPU / 2 GB / 40 GB | 11/11 |
| 2026-11-29 | 1bff629 | wordpress | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11 |
| 2026-11-29 | 1bff629 | forgejo | a VPS, 1 vCPU / 1 GB / 25 GB | 11/11. By hand: a 3 MB Git LFS file pushed and cloned back over HTTPS with an access token, byte for byte |
| 2026-11-29 | 1bff629 | grafana | a VPS, 2 vCPU / 4 GB / 40 GB | 11/11 |
| 2026-11-29 | 1bff629 | openwebui | a VPS, 2 vCPU / 2 GB / 25 GB | 11/11 |
| 2026-11-29 | 8ac6305 | ghrunner | a VPS, 1 vCPU / 1 GB / 25 GB, with `--root-password-file` | 11/11. The password check runs from `/usr/local/lib/vps-apps-auth`, restarts 0, and wrote its note in `/var/lib/vps-apps-auth` |
| 2026-11-29 | 8ac6305 | glrunner | a VPS, 1 vCPU / 1 GB / 25 GB, with `--root-password-file` | 11/11 |
| 2026-11-29 | 8ac6305 | qdrant | a VPS, 1 vCPU / 1 GB / 25 GB, with `--root-password-file` | 11/11. The page's responses carry the two cross-origin headers through the proxy |
| 2026-11-29 | 6e4f216 | ghrunner, glrunner and qdrant, each installed from the previous release and moved with `rc update` | three VPS, 1 vCPU / 1 GB / 25 GB | checks 19, 20 and 22 passed after the move. On two of the three the first `rc update` stopped at a Docker Hub pull limit and changed nothing (the old login stayed in place); the second run moved them |
| 2026-11-29 | ea1dc1c | grafana | a RareCloud cloud VM, 2 vCPU / 4 GB / 50 GB | 11/11. Checks 3, 7 and 18 first failed from the tester's PC, whose DNS resolver answered the sslip.io names with another address (a self-signed page); with curl pinned to the VPS's address (`resolve` lines in a curlrc), all three passed. Tempo held 24 MiB of its own memory at rest (115 MiB counted with its page cache, under its 128 MB limit, no OOM kill) |
| 2026-11-29 | d9e62e7, moved to ea1dc1c with `rc update` | grafana | the same VM, reinstalled | checks 1 to 3 on d9e62e7, then the README's steps and `rc update` (52 s): Tempo created and Grafana recreated, every earlier `.env` line and the Loki login kept byte for byte, `loki.yaml` unchanged; check 18 passed; a second `rc update` changed nothing |
| 2026-12-04 | ab62c33 | postgresql | a cloud VM with a second, private network card, with `--root-password-file` | 11/11. The recipe picked the public IPv4 address, not the private one |
| 2026-12-11 | c750775 | qdrant | a RareCloud cloud VM, 2 vCPU / 4 GB / 50 GB, with `--root-password-file` | 11/11 |
| 2026-12-11 | c750775 | openwebui, then `rc vectordb` to the qdrant server above | a RareCloud cloud VM, 2 vCPU / 4 GB / 50 GB | 11/11. `rc vectordb qdrant` saved the address with :443 (`.env` 0600, container `VECTOR_DB=qdrant`); a file in a knowledge base put one point each in `open-webui_files` and `open-webui_knowledge` on the Qdrant; a wrong key, `http://` and a read-only access token were refused with the `.env` byte for byte the same; `rc vectordb chroma` removed the Qdrant lines; killing the ssh client during the wait put the previous `.env` back (same sha256) and Open WebUI answered again; `rc update` clean. The first switch, minutes after the reboot of check 11, took 300 s (Open WebUI started 4 min 20 s after it was recreated), so the default wait went from 300 to 600 s; a second switch took 84 s |
| 2026-12-16 | d975cfd | nodejs | a RareCloud cloud VM, 1 vCPU / 2 GB (the smallest; there is no 1 GB cloud VM) | 10/11: check 27 failed. It found that `rc update` failed on every Node.js server (`apt_safe: command not found`: rc did not load `lib/apt.sh`), and that the check's bare repository had HEAD `master` while it pushed `main`, so the clone checked out nothing. Both fixed in 0c276e9 |
| 2026-12-16 | 69dc011 | nodejs | a RareCloud cloud VM, 1 vCPU / 2 GB | 11/11, with the script as committed. Install 8 min 8 s, peak memory 571 MiB; port 3000 dropped from outside over IPv4; `rc update` exit 0 (Node.js and PM2 up to date); with the app stopped, `rc status` said it does not answer on 127.0.0.1:3000. IPv6 not tested: the VM had no global IPv6 address and the tester's PC no IPv6 route |
| 2026-12-16 | d5dd07a | python | a RareCloud cloud VM, 1 vCPU / 2 GB (the smallest; there is no 1 GB cloud VM) | 11/11, with the script as committed. Install 7 min 53 s, including one attempt that failed while Ubuntu's security mirror was mid-sync, recovered by the install's own retry (attempts=2); peak memory 623 MiB; Python 3.15.3 managed by uv, not Ubuntu's; `rc update` exit 0, with `~/app`, its `.venv` and `~/start.sh` byte for byte the same; as python, `systemctl restart app` worked and `systemctl restart cron` was refused, and `journalctl -u app` showed the app's output; the app saw `https` and the visitor's real IP address; port 8000 dropped from outside over IPv4. IPv6 not tested: the VM had no global IPv6 address and the tester's PC no IPv6 route |
| 2026-12-18 | 1f60b75 | valkey | a RareCloud cloud VM, 2 vCPU / 4 GB, with `--root-password-file` | 11/11, release smoke of 1f60b75, with the script as committed. Valkey 9.2.2 over TLS from the tester's PC; peak memory 621 MiB |
| 2026-12-18 | 1f60b75 | nodejs | the same VM, reinstalled | 11/11. Node.js v26.15.1, PM2 7.1.4; port 3000 dropped from outside over IPv4; peak memory 780 MiB |
| 2026-12-18 | 1f60b75 | python | the same VM, reinstalled | 11/11. Python 3.15, uv 0.13.15; port 8000 dropped from outside over IPv4; peak memory 649 MiB |
| 2026-12-18 | 1f60b75 | postgresql | a second RareCloud cloud VM, 2 vCPU / 4 GB, reinstalled, with `--root-password-file` | 11/11. With the new firewall template, 5432 has its own `tcp dport 5432 accept` rule and psql connected over TLS 1.3 from the tester's PC |
| 2026-12-18 | 40dc953, moved to 1f60b75 with `rc update` | n8n | a RareCloud cloud VM, 2 vCPU / 4 GB | checks 1 to 3 on 40dc953, then the README's steps and `rc update` (24 s): `.env`, credentials, configs and every container unchanged, the nft ruleset unchanged; after a reboot the same rules, no ordering cycle, HTTPS served with a valid certificate; a second `rc update` changed nothing. Then 1f60b75's checks 4 and 11 on the moved server: 11 passed; 4 passed every step up to its own `rc update`, which stopped at a Docker Hub pull limit on the VM's address and changed nothing (one `rc update` of n8n used 25 of the 100 pulls an hour); run again by hand once the limit reset, it passed and changed nothing. IPv6 not tested on any of these runs: the VMs had no global IPv6 address and the tester's PC no IPv6 route |
| 2026-12-18 | 12d0e88 | nodejs | a classic VPS (Virtualizor, 1 vCPU / 2.5 GB) on the Ubuntu 24.04 template of 2024-04-26 (kernel 6.8.0-31, 392 packages behind), the recipe run 4 minutes after first boot | 10/11 with the script as committed: check 27 failed at "node's keys are not root's", because it still compares node's whole `authorized_keys` with root's (`cmp`) and the file now carries the managed block's marker lines. With that one line changed to compare the block's keys with root's (fixed in the same PR, #32), check 27 passed in full: deploy and update as node, `rc update`, a Docker restart and a reboot. Paused to ready in 1 min 44 s (2026-12-18 launch: about 27 min); "apt: automatic upgrades paused" before the first step, "resumed" at ready with an `apt-daily-upgrade.service` run started, the marker gone. A second root key reached node's block in 0.2 s and node logged in with it; removed, it left the block in 0.15 s and the login was refused. `systemctl mask --now vps-apps-node-keys.path` succeeded (the link in `/etc/systemd/system`, the units in `/usr/local/lib/systemd/system`); a root key added afterwards stayed out of the block, also after a reboot and after `rc update` (mask, block and file checksum unchanged) |
| 2026-12-18 | 12d0e88 | python | a second classic VPS, the same template and plan, the recipe run 4 minutes after first boot | 10/11 with the script as committed: check 28 failed the same way ("python's keys are not root's"); with the same one-line change it passed in full. Paused to ready in 1 min 42 s, resumed at ready with an upgrade run, the marker gone. A second root key reached python's block in 0.18 s and python logged in with it; removed, it left in 0.13 s and the login was refused |
| 2026-12-18 | 12d0e88 | nodejs (checks 1, 2, 3) | a third classic VPS, the same template and plan, with `unattended-upgrade` installing packages when the recipe ran (`20auto-upgrades` set to 1 by hand: the template ships 0, and the installer's packages step turns it on, which is what started the upgrade on 2026-12-18) | 3/3. The pause stopped the timers and the running upgrade: its log says "SIGTERM received, will stop" 0.9 s later; its last dpkg run had ended with a package installed and its trigger processed; `dpkg --audit` clean afterwards. The lock wait took 5 s, paused to ready 1 min 43 s, resumed with a new upgrade run |
| 2026-12-18 | 12d0e88 | valkey | a RareCloud cloud VM, 2 vCPU / 4 GB, with `--root-password-file` | 11/11, with the script as committed. Ready in 183 s, paused and resumed in the install log. Valkey 9.2.2 over TLS from the tester's PC |
