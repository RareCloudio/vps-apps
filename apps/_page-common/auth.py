#!/usr/bin/env python3
"""vps-apps-auth: the password check behind the server page (apps/_page-common/pagelib.py).

The page itself never sees a password hash and never has root rights. It asks this service one
question over a unix socket: is this the server's root password, yes or no. This service runs on the
host as the system user vps-apps-auth, whose only extra right is the group shadow, so it can read
/etc/shadow (root:shadow 0640 on Ubuntu); systemd gives it no network, no capabilities and a
read-only file system (page.sh, page_auth_service_unit). systemd makes the socket
(/run/vps-apps-auth/auth.sock, vps-apps-auth:vps-apps-page 0660, in a root:vps-apps-page 0750
directory) and hands it over on fd 3, so only the page's user and root can connect.

Which password opens the page:
  - the root password, read from /etc/shadow on every check, so a password changed with passwd or
    reset from the hosting panel applies at once;
  - only when root has no usable password (a locked or empty hash: "!", "*", "!$y$...", ""), the
    install password, whose hash the install wrote to /etc/vps-apps-auth/install.hash
    (root:vps-apps-auth 0640). While root has a password, the install password is refused.
Both are checked with libxcrypt's crypt(3) through ctypes, which takes every hash Ubuntu writes
(yescrypt "$y$", Ubuntu 24.04's default, SHA-512 "$6$") and bcrypt "$2a$" (the hash older runner
servers kept for Caddy). Python's own crypt module was removed in Python 3.13 (PEP 594). A
result is compared with hmac.compare_digest.

The limit on wrong passwords lives here, the one place every check goes through. The numbers are
below, in one place. The state is in memory: a restart of this service (systemctl restart
vps-apps-auth, which is also how the owner lifts a lock early) forgets every lock and count.

The protocol: one JSON object on one line, at most MAX_REQUEST bytes, answered by one JSON line.
  {"op": "check", "address": "<client IP>", "password": "<password>"}
     -> {"result": "ok"} | {"result": "failed"[, "retry_after": s]} | {"result": "locked",
        "retry_after": s} | {"result": "unavailable"} | {"result": "error"}
  {"op": "ping"} -> {"result": "pong"} (the install and rc check that the service answers)
The log (stderr, so the journal, which stamps the time) gets the client address and the result,
nothing else. The password is never logged, written or put in argv or the environment.

Command line (as root on the host, or by the service unit):
  auth.py serve [--listen PATH] [--shadow PATH] [--install-hash PATH]
  auth.py hash          the password on stdin, a new yescrypt hash on stdout
  auth.py ping [--socket PATH] [--timeout SECONDS]
Standard library only.
"""

import argparse
import collections
import ctypes
import hmac
import ipaddress
import json
import math
import os
import socket
import sys
import time

# --- The limits, all here -------------------------------------------------------------------------
# Wrong passwords from one client address before it is locked. An IPv6 client counts by its /64,
# since one host usually holds a whole /64.
MAX_FAILURES = 5
IPV6_PREFIX = 64
# The first lock, in seconds. Every further wrong password from that address, once a lock is over,
# locks it again for twice as long, up to LOCK_MAX.
LOCK_FIRST = 60
LOCK_MAX = 3600
# An address with no wrong password for this long starts over. A right password starts it over too.
FORGET_AFTER = 24 * 3600
# The brake for many addresses at once: when more than GLOBAL_LIMIT wrong passwords came in within
# GLOBAL_WINDOW seconds, from all addresses together, every check takes at least BRAKE_SECONDS. The
# checks are answered one after another, so that caps guessing at one password per BRAKE_SECONDS for
# the whole server. One address alone is locked after MAX_FAILURES, long before it can turn the
# brake on, and a locked address is answered at once, without waiting.
GLOBAL_LIMIT = 20
GLOBAL_WINDOW = 600
BRAKE_SECONDS = 3
# The most addresses kept in memory. Past it, a new address is not tracked on its own (the brake
# still counts its failures).
MAX_TRACKED = 10000
# The largest request, the longest password, and how long a client may take to send its request.
MAX_REQUEST = 4096
MAX_PASSWORD = 1024
READ_TIMEOUT = 5

SHADOW = "/etc/shadow"
INSTALL_HASH = "/etc/vps-apps-auth/install.hash"
SOCKET = "/run/vps-apps-auth/auth.sock"
MAX_FILE = 1 << 20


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
        """True when crypt(password, stored) gives stored back. crypt answers a failure with a
        string that starts with "*" and never equals its setting (crypt(3), RETURN VALUES), and this
        check refuses one anyway. The service runs one check at a time, so crypt's static result
        buffer is never shared."""
        try:
            setting = stored.encode("ascii")
        except UnicodeEncodeError:
            return False
        if not setting or setting.startswith((b"*", b"!")) or b"\0" in password:
            return False
        out = self._crypt(password, setting)
        if not out or out.startswith(b"*"):
            return False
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


def usable(stored):
    """A hash that can be a password: not empty, not locked ("!", "!!", "!" before a hash) and not
    "no password" ("*")."""
    return bool(stored) and stored[0] not in "!*"


def read_small(path):
    with open(path, "rb") as f:
        data = f.read(MAX_FILE + 1)
    if len(data) > MAX_FILE:
        raise ValueError(f"{path} is too large")
    return data.decode("utf-8", "replace")


class Checker:
    """Which password opens the page, and whether this one is it."""

    def __init__(self, crypt, shadow=SHADOW, install_hash=INSTALL_HASH):
        self.crypt = crypt
        self.shadow = shadow
        self.install_hash = install_hash

    def root_hash(self):
        """root's hash field in the shadow file, None without a root line. Fails (OSError,
        ValueError) when the file cannot be read: the caller then answers unavailable, and never
        falls back to the install password."""
        for line in read_small(self.shadow).splitlines():
            fields = line.split(":")
            if fields[0] == "root":
                return fields[1] if len(fields) > 1 else ""
        return None

    def stored(self):
        """The hash a check is made against: root's when it is usable, else the install password's
        when there is a usable one, else None."""
        root = self.root_hash()
        if root is not None and usable(root):
            return root
        try:
            lines = read_small(self.install_hash).splitlines()
        except FileNotFoundError:
            return None
        install = lines[0].strip() if lines else ""
        return install if usable(install) else None

    def matches(self, password, stored):
        return self.crypt.matches(password, stored)


class Limiter:
    """Per-address failures and locks, and the global brake. Times come from clock (monotonic)."""

    def __init__(self, clock=time.monotonic):
        self.clock = clock
        # key -> [failures, locks so far, locked until, last failure]
        self.entries = {}
        self.recent = collections.deque()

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
        while self.recent and self.recent[0] <= now - GLOBAL_WINDOW:
            self.recent.popleft()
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

    def braking(self, now):
        self.prune(now)
        return len(self.recent) > GLOBAL_LIMIT

    def failed(self, key, now):
        """Records a wrong password; returns the seconds of the lock it starts, 0 when none."""
        self.recent.append(now)
        while len(self.recent) > 4 * GLOBAL_LIMIT:
            self.recent.popleft()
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

    def succeeded(self, key):
        self.entries.pop(key, None)


class Service:
    """Answers one request. clock, sleep and log are passed in, so tests use a fake clock."""

    def __init__(self, checker, limiter, clock=time.monotonic, sleep=time.sleep, log=None):
        self.checker = checker
        self.limiter = limiter
        self.clock = clock
        self.sleep = sleep
        self.log = log or (lambda address, result: print(f"{address} {result}", file=sys.stderr, flush=True))

    def answer(self, raw):
        try:
            req = json.loads(raw.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            return {"result": "error"}
        if not isinstance(req, dict):
            return {"result": "error"}
        if req == {"op": "ping"}:
            return {"result": "pong"}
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
        brake = self.limiter.braking(now)
        start = self.clock()
        try:
            stored = self.checker.stored()
        except (OSError, ValueError):
            stored = None
        if stored is None:
            self.log(shown, "unavailable")
            return {"result": "unavailable"}
        try:
            password = req["password"].encode("utf-8")
        except UnicodeEncodeError:
            password = b""
        ok = 1 <= len(password) <= MAX_PASSWORD and b"\0" not in password and self.checker.matches(password, stored)
        password = b""
        if brake:
            wait = BRAKE_SECONDS - (self.clock() - start)
            if wait > 0:
                self.sleep(wait)
        if ok:
            self.limiter.succeeded(key)
            self.log(shown, "ok")
            return {"result": "ok"}
        lock = self.limiter.failed(key, self.clock())
        self.log(shown, "failed")
        return {"result": "failed", "retry_after": lock} if lock else {"result": "failed"}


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


def serve(listener, service):
    """Answers one connection after another, for ever. Nothing a client sends can stop it."""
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
    sub.add_parser("hash")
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
    service = Service(Checker(Crypt(), args.shadow, args.install_hash), Limiter(clock), clock, time.sleep)
    print("vps-apps-auth: ready", file=sys.stderr, flush=True)
    serve(listener, service)
    return 0


if __name__ == "__main__":
    import signal

    # Without a handler, SIGTERM would kill the process without unwinding; this ends it cleanly.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    sys.exit(main(sys.argv[1:]))
