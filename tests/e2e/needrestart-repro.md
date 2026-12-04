# needrestart repro

Proves on a real, fresh Ubuntu 24.04 VPS that a package upgrade run by another process while the
installer runs never restarts `vps-apps-install.service`, and that the install finishes in normal time.

## What used to happen

needrestart runs at the end of every apt run (apt's `DPkg::Post-Invoke` hook) and, on Ubuntu 24.04,
restarts without asking every service that still uses a library the upgrade replaced. When another
process (a provider's first-boot script, or unattended-upgrades) upgraded a library the installer had
loaded, needrestart ran `systemctl restart ... vps-apps-install.service`. That killed the running
install, and because the unit is a oneshot, `systemctl restart` then waited for the new run to finish.
The new run waited for the dpkg lock, which the apt run that called needrestart still held. Nothing
moved until the 600 second lock wait or the bootstrap's time budget ran out.

The fix: `/etc/needrestart/conf.d/vps-apps.conf` (from `base/files/needrestart-vps-apps.conf`) tells
needrestart never to restart the installer and the other units that must not be cut short (the runner
registrations, Qdrant's new API key, PostgreSQL's certificate sync, new password and boot check, and
the weekly prune). The recipe writes it before it starts the installer, and `install.sh` and
`rc update` write it again.

## Run

Use a VPS you created for this test, never a customer's server.

1. Start a normal smoke run in one terminal, for example the Docker app with checks 1, 2 and 3
   (`tests/e2e/README.md`). Check 2 waits for `ready`, so the install runs under your eyes.

2. In a second terminal, log in to the VPS as root and check that the exclusion is in place and
   needrestart is installed:

   ```bash
   cat /etc/needrestart/conf.d/vps-apps.conf
   dpkg-query -W needrestart
   ```

3. About a minute into the install, while the installer runs (`systemctl is-active
   vps-apps-install.service` says `activating`), start the trigger as its own service, the way a
   provider's script or unattended-upgrades would run it:

   ```bash
   date -u
   systemd-run --unit=rc-repro -E DEBIAN_FRONTEND=noninteractive \
     apt-get -o DPkg::Lock::Timeout=900 -y install --reinstall libc6
   ```

   Reinstalling `libc6` replaces `libc.so.6`, which every process of the installer has loaded, so
   needrestart picks the installer's unit. The lock timeout lets the trigger wait while the installer's
   own apt run holds the dpkg lock, instead of failing at once.

4. Optional, while the installer still runs: list what needrestart would do now. List mode (`-r l`)
   restarts nothing, and `-l` checks libraries only, so no kernel notice waits for a key press.

   ```bash
   needrestart -r l -l -v 2>&1 | grep -E 'eval .*vps-apps\.conf|vps-apps-install'
   ```

   It shows `eval /etc/needrestart/conf.d/vps-apps.conf`, and `vps-apps-install.service` only under
   "Service restarts being deferred".

## What to check afterwards

- The trigger finished on its own within a few minutes and needrestart deferred the installer:

  ```bash
  # What needrestart restarted: must NOT name vps-apps-install.service.
  journalctl -u rc-repro -o cat | sed -n '/^Restarting services/,/^$/p'
  # What it left alone: MUST name vps-apps-install.service.
  journalctl -u rc-repro -o cat | sed -n '/^Service restarts being deferred/,/^$/p'
  ```

  Check the two sections separately. needrestart prints each deferred unit as the
  `systemctl restart <unit>` command it did not run, sorted by name, so the installer is near the end
  of the deferred list and its line there looks like a restart. Other services (for example `fwupd`
  and `upower`) may be restarted; that is expected.

- The installer was never stopped or started again:

  ```bash
  journalctl -u vps-apps-install.service --no-pager -o short-iso
  cat /var/lib/vps-apps/attempts
  ```

  One `Starting vps-apps-install.service` line and one `Finished vps-apps-install.service` line, no
  `Stopping` line and no SIGTERM, and `attempts` is `1`.

- The install finished in normal time: check 2 of the smoke run passes, and in
  `/var/log/vps-apps-install.log` the time from the first `arguments ok` line to `install.sh: ready` is
  in the usual 3 to 6 minutes, plus at most the time the trigger's own apt run held the dpkg lock.

## Seeing the old failure (optional)

The same steps with the base commit of the fix (the commit before it) show the old failure: the
trigger's journal has `vps-apps-install.service` in its "Restarting services" section, the installer's
journal shows it stopped with SIGTERM and started again, and the trigger hangs until the dpkg lock
wait runs out. That costs a VPS and a certificate from the shared Let's Encrypt limit, so do it only
when the fix itself is in doubt.
