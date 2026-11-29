#!/usr/bin/env python3
"""vps-apps-auth: the password check behind the server page (apps/_page-common/pagelib.py).

The page itself never sees a password hash and never has root rights. It asks this service one
question over a unix socket: is this the server's root password, yes or no. This service runs on the
host as the system user vps-apps-auth, whose only extra right is the group shadow, so it can read
/etc/shadow (root:shadow 0640 on Ubuntu); systemd gives it no network, no capabilities and a
read-only file system (page.sh, page_auth_service_unit). systemd makes the socket
(/run/vps-apps-auth/auth.sock, vps-apps-auth:vps-apps-page 0660, in a root:vps-apps-page 0750
directory) and hands it over on fd 3, so only the page's user and root can connect.

Which password opens the page (Checker):
  - the root password, read from /etc/shadow on every check, so a password changed with passwd or
    reset from the hosting panel applies at once;
  - only when root has no password hash at all (the field is empty, or only "!" and "*": "!", "*",
    "!!", "!*"), the install password, whose hash the install wrote to
    /etc/vps-apps-auth/install.hash (root:vps-apps-auth 0640). While root has a password, the
    install password is refused. Once this service has seen any root hash (usable, locked or
    expired), it notes so in SEEN, in its own state directory (StateDirectory=, 0700, the one host
    path it may write), and never takes the install password again, even after root's password is removed
    (passwd -d) and before rc update deletes the old install hash. A note it cannot write is kept
    in memory until a restart; one it cannot read counts as there.
  - Nothing when the shadow file has no root line: that is a broken file, not a root without a
    password, so it is "unavailable", never the install password.
  - Nothing at all when root's password is locked ("!" or "*" in front of a hash, as passwd -l and
    usermod -L leave it): locking root's password must never bring the install password back. Nor
    when root's account or password has expired by the dates in /etc/shadow (shadow(5), as
    pam_unix reads them): an expired account, a password past its inactive days, or a password
    that must be changed first (last change 0, or as old as its maximum age). Over SSH such a
    password asks for a new one; the page cannot, so it says so and checks nothing.
Both are checked with libxcrypt's crypt(3) through ctypes, which takes every hash Ubuntu writes
(yescrypt "$y$", Ubuntu 24.04's default, SHA-512 "$6$") and bcrypt "$2a$" (the hash older runner
servers kept for Caddy). A hash of a method this libcrypt does not know makes crypt fail whatever
the password: that is "unavailable", never a wrong password that counts. Python's own crypt module
was removed in Python 3.13 (PEP 594). A result is compared with hmac.compare_digest.

The limit on wrong passwords lives here, the one place every check goes through (Limiter). The
numbers are below, in one place. The state is in memory: a restart of this service (systemctl
restart vps-apps-auth, which is also how the owner lifts a lock early) forgets every lock and count.

How the brake keeps one guess per brake period: nothing here ever sleeps. The service answers one
connection after another; while the brake is on, it checks at most one password per brake period
for the whole server, and a check that comes before the next one is due is answered at once with
"busy" and the seconds to wait, without crypt and without counting. A locked address, and a client
that hung up before its turn, are answered or dropped at once as well. So every answer comes within
one crypt call, nobody's check waits behind a sleeping one, and the page's connection slots are
never held by the brake.

The turn goes to whoever asks first once it is due, and a "busy" costs an attacker nothing, so an
attacker who asks from many addresses several times a second takes nearly every turn. Two things
follow:
  - An address that logged in within TRUST_FOR (an IPv4 address or an IPv6 /64, the limiter's key)
    skips the brake: its check runs at once and neither takes nor moves the brake's turn. It keeps
    its own limit (MAX_FAILURES, then the doubling locks), and one wrong password from it ends its
    trust until its next right one. Nobody gets in this set without the password; someone who
    shares the owner's address (the same NAT) gets one check past the brake after each of the
    owner's logins, and never more than the address's own limit. The set is in memory, at most
    MAX_TRUSTED addresses, the oldest out first, so a restart of this service forgets it.
  - Anyone else under such an attack (a first-time visitor, the owner from a new address, or after
    a restart of this service) is told to wait and may not get a turn. Over SSH,
    systemctl restart vps-apps-auth ends the brake; SSH is the other way in.

The protocol: one JSON object on one line, at most MAX_REQUEST bytes, answered by one JSON line.
  {"op": "check", "address": "<client IP>", "password": "<password>"}
     -> {"result": "ok", "fingerprint": f} | {"result": "failed"[, "retry_after": s]}
        | {"result": "locked", "retry_after": s} | {"result": "busy", "retry_after": s}
        | {"result": "unavailable"} | {"result": "expired"} | {"result": "error"}
  {"op": "session", "fingerprint": f} -> {"result": "valid"} | {"result": "ended"}
     The fingerprint names the hash that opened the page, as an HMAC with a key this process made
     at its start: never the hash. A page session keeps it and asks again now and then (pagelib);
     "ended" once root's hash changed (or the fallback's, or root's state), and after a restart of
     this service, since the key is new. No password is checked and nothing is counted.
  {"op": "ping"} -> {"result": "pong"} (the install and rc check that the service answers)
The log (stderr, so the journal, which stamps the time) gets the client address and the result,
nothing else. The password is never logged, written or put in argv or the environment.

Command line (as root on the host, or by the service unit):
  auth.py serve [--listen PATH] [--shadow PATH] [--install-hash PATH] [--seen PATH]
  auth.py hash          the password on stdin, a new yescrypt hash on stdout
  auth.py root-state [--shadow PATH]   prints usable, none, locked, expired or unreadable
  auth.py ping [--socket PATH] [--timeout SECONDS]
Standard library only.
"""

import argparse
import collections
import ctypes
import hashlib
import hmac
import ipaddress
import json
import math
import os
import re
import secrets
import select
import socket
import sys
import time

# --- The limits, all here -------------------------------------------------------------------------
# Wrong passwords from one client address before it is locked. An IPv6 client counts by its /64,
# since one host usually holds a whole /64. That needs the client's own IPv6 address, which the
# page gets only once the proxy's Docker network has IPv6: until then Docker's userland proxy
# relays every IPv6 visitor from one address, the network's gateway, so all IPv6 visitors share one
# count and one lock (the README says what that means).
MAX_FAILURES = 5
IPV6_PREFIX = 64
# The first lock, in seconds. Every further wrong password from that address, once a lock is over,
# locks it again for twice as long, up to LOCK_MAX.
LOCK_FIRST = 60
LOCK_MAX = 3600
# An address with no wrong password for this long starts over. A right password starts it over too.
FORGET_AFTER = 24 * 3600
# The brake for many addresses at once, from all addresses together: (more than this many wrong
# passwords, within this many seconds, one check per this many seconds), the strongest first. While
# one holds, the server checks at most one password per its seconds (see above). Under a sustained
# attack the brake climbs to 30 seconds, so the worst case is about 3,250 guesses on the first day
# and 2,880 a day after that (TheGlobalBrake simulates it). One address alone is locked after
# MAX_FAILURES, long before it can turn the brake on.
BRAKE = (
    (500, 24 * 3600, 30),
    (100, 3600, 10),
    (20, 600, 3),
)
# The most addresses kept in memory. Past it, a new address is not tracked on its own (the brake
# still counts its failures).
MAX_TRACKED = 10000
# An address that logged in skips the brake for this long after its last right password, and the
# most such addresses kept, the oldest out first (see above).
TRUST_FOR = 30 * 24 * 3600
MAX_TRUSTED = 1000
# The largest request, and how long a client may take to send its request.
MAX_REQUEST = 4096
READ_TIMEOUT = 5
# The longest password, in bytes: libxcrypt refuses a passphrase of CRYPT_MAX_PASSPHRASE_SIZE (512)
# bytes or more (crypt.h), so no hash can hold a longer one. page.sh (VA_PAGE_MAX_PASSWORD) and the
# login form (pagelib.MAX_PASSWORD) take the same.
MAX_PASSWORD = 511

SHADOW = "/etc/shadow"
INSTALL_HASH = "/etc/vps-apps-auth/install.hash"
# The note that root has had a password hash, in the service's StateDirectory=.
SEEN = "/var/lib/vps-apps-auth/root-had-password"
SOCKET = "/run/vps-apps-auth/auth.sock"
MAX_FILE = 1 << 20
FINGERPRINT = re.compile(r"[0-9a-f]{64}")


class Crypt:
    """libxcrypt's crypt(3) and crypt_gensalt_rn(3), through ctypes."""

    # CRYPT_GENSALT_OUTPUT_SIZE in libxcrypt's crypt.h.
    GENSALT_SIZE = 192

    def __init__(self, name="libcrypt.so.1"):
        lib = ctypes.CDLL(name, use_errno=True)
        self._crypt = lib.crypt
        self._crypt.restype = ctypes.c_char_p
        self._crypt.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        self._gensalt = lib.crypt_gensalt_rn
        self._gensalt.restype = ctypes.c_char_p
        self._gensalt.argtypes = [ctypes.c_char_p, ctypes.c_ulong, ctypes.c_char_p, ctypes.c_int,
                                  ctypes.c_char_p, ctypes.c_int]

    def matches(self, password, stored):
        """True when crypt(password, stored) gives stored back, False when it gives another hash, and
        None when the hash cannot be checked at all. crypt answers a setting it cannot use (a method
        this libcrypt does not know, or no hash) with a string that starts with "*" and never equals
        its setting, whatever the password (crypt(3), RETURN VALUES). A stored value that is no whole
        hash of the method its prefix names gives back a hash of another length than its own,
        whatever the password, too (a "hash" of 8 characters is read as DES with a salt of 2). Both
        are None, so they are never counted as a wrong password. The service runs one check at a
        time, so crypt's static result buffer is never shared."""
        try:
            setting = stored.encode("ascii")
        except UnicodeEncodeError:
            return None
        if not setting or setting.startswith((b"*", b"!")):
            return None
        if b"\0" in password:
            return False
        out = self._crypt(password, setting)
        if not out or out.startswith(b"*") or len(out) != len(setting):
            return None
        return hmac.compare_digest(out, setting)

    def hash(self, password, prefix=b"$y$"):
        """A new hash of password, with a salt from the operating system's random source
        (crypt_gensalt(3): a null rbytes "obtains random bytes from the operating system") and the
        method's default cost."""
        buf = ctypes.create_string_buffer(self.GENSALT_SIZE)
        salt = self._gensalt(prefix, 0, None, 0, buf, self.GENSALT_SIZE)
        if not salt or salt.startswith(b"*"):
            raise RuntimeError("crypt_gensalt failed")
        out = self._crypt(password, salt)
        if not out or not out.startswith(prefix):
            raise RuntimeError("crypt failed")
        return out.decode("ascii")


def no_hash(field):
    """A password field that holds no hash at all: empty, or only "!" and "*"."""
    return field.strip("!*") == ""


def usable(field):
    """A field that can be a password: a hash with no "!" or "*" in front of it."""
    return bool(field) and field[0] not in "!*"


def shadow_days(value):
    """A day count of /etc/shadow, None for an empty field (no limit). ValueError otherwise."""
    if value == "":
        return None
    if not value.isascii() or not value.isdigit():
        raise ValueError("not a day count")
    return int(value)


def expired(fields, today):
    """Whether pam_unix would refuse this shadow entry by its dates, or ask for a new password
    before anything else (modules/pam_unix/passverify.c, check_shadow_expiry, in linux-pam 1.6.0
    and later: "if (passed >= spent->sp_max)" with passed = curdays - sp_lstchg): the account
    expired, or the password must be changed (last change 0, or as old as its maximum age; a
    password past its inactive days is older than that too). linux-pam 1.5.3, Ubuntu 24.04's,
    compares with ">", a day later; this takes the stricter one. Fields that are missing or empty
    set no limit; every one is checked to be a day count."""
    fields = list(fields) + [""] * 9
    last, _, max_age, _, _, expire = (shadow_days(f) for f in fields[2:8])
    if expire is not None and today >= expire:
        return True
    if last == 0:
        return True
    return last is not None and max_age is not None and today - last >= max_age


def read_small(path):
    with open(path, "rb") as f:
        data = f.read(MAX_FILE + 1)
    if len(data) > MAX_FILE:
        raise ValueError(f"{path} is too large")
    return data.decode("utf-8", "replace")


class Checker:
    """Which password opens the page, and whether this one is it."""

    def __init__(self, crypt, shadow=SHADOW, install_hash=INSTALL_HASH, today=None, seen=SEEN):
        self.crypt = crypt
        self.shadow = shadow
        self.install_hash = install_hash
        self.today = today or (lambda: int(time.time() // 86400))
        self.seen = seen
        self.seen_here = False

    def root_fields(self):
        """root's fields in the shadow file. Fails (OSError, ValueError) when the file cannot be
        read or has no root line: the caller then answers unavailable, and never falls back to the
        install password."""
        for line in read_small(self.shadow).splitlines():
            fields = line.split(":")
            if fields[0] == "root":
                return fields
        raise ValueError("no root line")

    def root_state(self):
        """(state, hash): "usable" with root's hash; "none" when root has no hash at all; "locked"
        for a hash behind "!" or "*"; "expired" by the dates (expired()). Fails as root_fields
        does, and with ValueError for dates that are not day counts."""
        fields = self.root_fields()
        field = fields[1] if len(fields) > 1 else ""
        if no_hash(field):
            return "none", None
        if not usable(field):
            return "locked", None
        if expired(fields, self.today()):
            return "expired", None
        return "usable", field

    def stored(self):
        """(state, hash): the hash a check is made against, root's when it is usable, else the
        install password's when root has no hash at all and there is a usable one. The state says
        why there is none: "none" (nothing to check), "locked" or "expired"."""
        state, root = self.root_state()
        if state != "none":
            self.note_root_hash()
            return state, root
        if self.root_had_hash():
            return "none", None
        try:
            lines = read_small(self.install_hash).splitlines()
        except FileNotFoundError:
            return "none", None
        install = lines[0].strip() if lines else ""
        return ("usable", install) if usable(install) else ("none", None)

    def note_root_hash(self):
        """Notes, once, that root has had a password hash (SEEN, 0600 by the unit's UMask)."""
        if self.seen_here:
            return
        self.seen_here = True
        try:
            os.close(os.open(self.seen, os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW, 0o600))
        except OSError:
            pass

    def root_had_hash(self):
        """Whether root has had a password hash: noted here, or in SEEN by this or an earlier run.
        A note that cannot be read counts as there."""
        if self.seen_here:
            return True
        try:
            os.lstat(self.seen)
        except FileNotFoundError:
            return False
        except OSError:
            return True
        return True

    def matches(self, password, stored):
        return self.crypt.matches(password, stored)


class Limiter:
    """Per-address failures and locks, and the global brake. Times come from clock (monotonic)."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        # key -> [failures, locks so far, locked until, last failure]
        self.entries = {}
        # The times of the latest wrong passwords, as many as the strongest brake counts.
        self.recent = collections.deque(maxlen=max(n for n, _, _ in BRAKE) + 1)
        # While the brake is on, no password is checked before this time.
        self.next_check = 0.0
        # key -> time of its last right password, the oldest first: these skip the brake.
        self.trusted = collections.OrderedDict()

    @staticmethod
    def key(address):
        """The address as the limiter counts it: an IPv4 address, or an IPv6 /64. ValueError for
        anything that is not one address."""
        if not isinstance(address, str) or not 2 <= len(address) <= 45:
            raise ValueError("not an address")
        ip = ipaddress.ip_address(address)
        if getattr(ip, "scope_id", None):
            raise ValueError("an address with a zone")
        if ip.version == 6 and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        if ip.version == 6:
            return str(ipaddress.ip_network(f"{ip}/{IPV6_PREFIX}", strict=False))
        return str(ip)

    def prune(self, now):
        if len(self.entries) >= MAX_TRACKED:
            for key, e in list(self.entries.items()):
                if e[2] <= now and e[3] <= now - FORGET_AFTER:
                    del self.entries[key]

    def locked_for(self, key, now):
        """Seconds left on the address's lock, 0 when it is not locked. An address quiet for
        FORGET_AFTER is forgotten here."""
        e = self.entries.get(key)
        if e is None:
            return 0
        if e[2] <= now and e[3] <= now - FORGET_AFTER:
            del self.entries[key]
            return 0
        return math.ceil(e[2] - now) if e[2] > now else 0

    def brake(self, now):
        """The seconds between two checks the brake asks for now, 0 when it is off."""
        for count, window, seconds in BRAKE:
            if len(self.recent) > count and self.recent[-(count + 1)] > now - window:
                return seconds
        return 0

    def wait(self, now):
        """Seconds until the next check is due while the brake is on, 0 when one may run now."""
        if not self.brake(now) or self.next_check <= now:
            return 0
        return math.ceil(self.next_check - now)

    def is_trusted(self, key, now):
        """Whether the address logged in within TRUST_FOR, so its check skips the brake."""
        last = self.trusted.get(key)
        if last is not None and now - last > TRUST_FOR:
            del self.trusted[key]
            return False
        return last is not None

    def failed(self, key, now, trusted=False):
        """Records a wrong password; returns the seconds of the lock it starts, 0 when none. While
        the brake is on (this failure included), the next check is due one brake period later,
        unless this check skipped the brake (trusted). Either way the address is trusted no more."""
        self.trusted.pop(key, None)
        self.recent.append(now)
        brake = self.brake(now)
        if brake and not trusted:
            self.next_check = now + brake
        e = self.entries.get(key)
        if e is None:
            self.prune(now)
            if len(self.entries) >= MAX_TRACKED:
                return 0
            e = self.entries[key] = [0, 0, 0.0, now]
        e[0] += 1
        e[3] = now
        if e[0] < MAX_FAILURES:
            return 0
        lock = min(LOCK_MAX, LOCK_FIRST * 2 ** min(e[1], 16))
        e[1] += 1
        e[2] = now + lock
        return lock

    def succeeded(self, key, now):
        """A right password: the address starts over, and skips the brake for TRUST_FOR."""
        self.entries.pop(key, None)
        self.trusted.pop(key, None)
        self.trusted[key] = now
        while len(self.trusted) > MAX_TRUSTED:
            self.trusted.popitem(last=False)


class Service:
    """Answers one request. clock and log are passed in, so tests use a fake clock."""

    def __init__(self, checker, limiter, clock=time.monotonic, log=None):
        self.checker = checker
        self.limiter = limiter
        self.clock = clock
        self.log = log or (lambda address, result: print(f"{address} {result}", file=sys.stderr, flush=True))
        # The key of the fingerprints, new at every start of the service.
        self.key = secrets.token_bytes(32)

    def fingerprint(self, stored):
        return hmac.new(self.key, stored.encode("utf-8"), hashlib.sha256).hexdigest()

    def answer(self, raw):
        try:
            req = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return {"result": "error"}
        if not isinstance(req, dict):
            return {"result": "error"}
        if req == {"op": "ping"}:
            return {"result": "pong"}
        if req.get("op") == "session":
            return self.session(req)
        if (req.get("op") != "check" or set(req) != {"op", "address", "password"}
                or not isinstance(req["address"], str) or not isinstance(req["password"], str)):
            return {"result": "error"}
        address = req["address"]
        try:
            key = self.limiter.key(address)
        except ValueError:
            self.log("-", "error")
            return {"result": "error"}
        # Shown as Python formats it: an address that parsed is plain text with no space or newline.
        shown = str(ipaddress.ip_address(address))
        now = self.clock()
        left = self.limiter.locked_for(key, now)
        if left:
            self.log(shown, "locked")
            return {"result": "locked", "retry_after": left}
        trusted = self.limiter.is_trusted(key, now)
        wait = 0 if trusted else self.limiter.wait(now)
        if wait:
            self.log(shown, "busy")
            return {"result": "busy", "retry_after": wait}
        try:
            state, stored = self.checker.stored()
        except (OSError, ValueError):
            state, stored = "unreadable", None
        if stored is None:
            result = "expired" if state == "expired" else "unavailable"
            self.log(shown, result)
            return {"result": result}
        try:
            password = req["password"].encode("utf-8")
        except UnicodeEncodeError:
            password = b""
        ok = False
        if 1 <= len(password) <= MAX_PASSWORD and b"\0" not in password:
            ok = self.checker.matches(password, stored)
        password = b""
        if ok is None:
            self.log(shown, "unavailable")
            return {"result": "unavailable"}
        if ok:
            self.limiter.succeeded(key, self.clock())
            self.log(shown, "ok")
            return {"result": "ok", "fingerprint": self.fingerprint(stored)}
        lock = self.limiter.failed(key, self.clock(), trusted)
        self.log(shown, "failed")
        return {"result": "failed", "retry_after": lock} if lock else {"result": "failed"}

    def session(self, req):
        """Whether a page session made with this fingerprint may go on: the hash that opened it is
        still the one a check is made against."""
        if set(req) != {"op", "fingerprint"} or not isinstance(req["fingerprint"], str) \
                or not FINGERPRINT.fullmatch(req["fingerprint"]):
            return {"result": "error"}
        try:
            _, stored = self.checker.stored()
        except (OSError, ValueError):
            stored = None
        if stored is not None and hmac.compare_digest(self.fingerprint(stored), req["fingerprint"]):
            return {"result": "valid"}
        return {"result": "ended"}


def read_request(conn):
    """One line from conn, within READ_TIMEOUT in all; None when it is longer than MAX_REQUEST, the
    client stalls or hangs up first."""
    deadline = time.monotonic() + READ_TIMEOUT
    data = b""
    while b"\n" not in data:
        left = deadline - time.monotonic()
        if left <= 0:
            return None
        conn.settimeout(left)
        chunk = conn.recv(MAX_REQUEST + 1 - len(data))
        if not chunk:
            break
        data += chunk
        if len(data) > MAX_REQUEST:
            return None
    line = data.split(b"\n", 1)[0]
    return line if line else None


def hung_up(conn):
    """True when the client has closed its socket. On a unix stream socket Linux reports POLLHUP
    once the peer has closed both directions (unix_poll: a closed peer marks this end
    SHUTDOWN_MASK), and not for a client that only shut down its writing side after its request,
    which still reads the answer. poll with a timeout of 0 never waits."""
    try:
        poller = select.poll()
        poller.register(conn, select.POLLIN)
        return any(events & (select.POLLHUP | select.POLLERR | select.POLLNVAL) for _, events in poller.poll(0))
    except (OSError, ValueError):
        return True


def serve(listener, service):
    """Answers one connection after another, for ever. Nothing a client sends can stop it. A
    request whose client hung up before its turn (the page gave up waiting) is dropped unread:
    no crypt, nothing counted."""
    while True:
        try:
            conn, _ = listener.accept()
        except OSError:
            if listener.fileno() < 0:
                return
            time.sleep(0.1)
            continue
        with conn:
            try:
                raw = read_request(conn)
                if raw is not None and hung_up(conn):
                    continue
                answer = service.answer(raw) if raw is not None else {"result": "error"}
                conn.settimeout(READ_TIMEOUT)
                conn.sendall(json.dumps(answer).encode("ascii") + b"\n")
            except Exception:  # noqa: BLE001 - one bad connection must never stop the service
                service.log("-", "error")


def ask(path, request, timeout=20):
    """One request to the service at path; its answer as a dict, or None when it cannot be had."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(timeout)
            s.connect(path)
            s.sendall(json.dumps(request).encode("utf-8") + b"\n")
            data = b""
            while b"\n" not in data and len(data) < 4096:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
        answer = json.loads(data.split(b"\n", 1)[0].decode("ascii"))
        return answer if isinstance(answer, dict) else None
    except (OSError, ValueError):
        return None


def systemd_listener():
    """The socket systemd passed on fd 3 (sd_listen_fds(3)), or None."""
    if os.environ.get("LISTEN_PID") != str(os.getpid()) or os.environ.get("LISTEN_FDS") != "1":
        return None
    for name in ("LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES"):
        os.environ.pop(name, None)
    return socket.socket(fileno=3)


def main(argv):
    parser = argparse.ArgumentParser(prog="auth.py")
    sub = parser.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("serve")
    s.add_argument("--listen", help="bind this socket path (tests); the unit gets its socket from systemd")
    s.add_argument("--shadow", default=SHADOW)
    s.add_argument("--install-hash", default=INSTALL_HASH)
    s.add_argument("--seen", default=SEEN)
    sub.add_parser("hash")
    r = sub.add_parser("root-state")
    r.add_argument("--shadow", default=SHADOW)
    p = sub.add_parser("ping")
    p.add_argument("--socket", default=SOCKET)
    p.add_argument("--timeout", type=float, default=10)
    args = parser.parse_args(argv)

    if args.cmd == "hash":
        password = sys.stdin.buffer.read(MAX_PASSWORD + 1)
        if not 1 <= len(password) <= MAX_PASSWORD or b"\0" in password:
            print("auth.py: the password must be 1 to %d bytes without a NUL byte" % MAX_PASSWORD, file=sys.stderr)
            return 1
        hashed = Crypt().hash(password)
        password = b""
        print(hashed)
        return 0
    if args.cmd == "root-state":
        try:
            state, _ = Checker(None, args.shadow, os.devnull).root_state()
        except (OSError, ValueError):
            state = "unreadable"
        print(state)
        return 0
    if args.cmd == "ping":
        return 0 if ask(args.socket, {"op": "ping"}, timeout=args.timeout) == {"result": "pong"} else 1

    listener = systemd_listener()
    if listener is None:
        if not args.listen:
            print("auth.py: no socket from systemd and no --listen", file=sys.stderr)
            return 2
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(args.listen)
        listener.listen(16)
    clock = time.monotonic
    service = Service(Checker(Crypt(), args.shadow, args.install_hash, seen=args.seen), Limiter(clock), clock)
    print("vps-apps-auth: ready", file=sys.stderr, flush=True)
    serve(listener, service)
    return 0


if __name__ == "__main__":
    import signal

    # Without a handler, SIGTERM would kill the process without unwinding; this ends it cleanly.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sys.exit(main(sys.argv[1:]))
