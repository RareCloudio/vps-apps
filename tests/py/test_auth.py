"""Unit tests of apps/_page-common/auth.py, the password check behind the server page.

Run by tests/page_common.bats (python3 -m unittest). Every clock is a fake one: the lockout and the
global brake are checked to the second without waiting.
"""

import importlib.util
import io
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
AUTH_PY = os.path.join(HERE, "..", "..", "apps", "_page-common", "auth.py")

spec = importlib.util.spec_from_file_location("auth", AUTH_PY)
auth = importlib.util.module_from_spec(spec)
spec.loader.exec_module(auth)

CRYPT = auth.Crypt()
# A bcrypt hash of "Secret123", made by `caddy hash-password --algorithm bcrypt --bcrypt-cost 10` in
# the proxy's image: what RUNNER_PAGE_AUTH_HASH holds on a runner server installed before the page
# had its own login. rc update keeps it as the install password's hash.
CADDY_BCRYPT = "$2a$10$mehBPkh4eStFxjoDPhBLJuNo8FQCZv34eAgAUxPFiSFsTWfU/MplG"


class Clock:
    """A fake monotonic clock; sleep moves it forward and records the wait."""

    def __init__(self, now=1000.0):
        self.now = now
        self.slept = []

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.now += seconds


class Files:
    """A shadow file and an install hash file in a temp dir."""

    def __init__(self, root_hash=None, install_hash=None, other_lines=()):
        self.dir = tempfile.mkdtemp()
        self.shadow = os.path.join(self.dir, "shadow")
        self.install = os.path.join(self.dir, "install.hash")
        self.set_root(root_hash, other_lines)
        if install_hash is not None:
            with open(self.install, "w", encoding="ascii") as f:
                f.write(install_hash + "\n")

    def set_root(self, root_hash, other_lines=()):
        lines = ["daemon:*:19000:0:99999:7:::"]
        if root_hash is not None:
            lines.append(f"root:{root_hash}:19000:0:99999:7:::")
        lines += list(other_lines)
        with open(self.shadow, "w", encoding="ascii") as f:
            f.write("\n".join(lines) + "\n")


def yescrypt(password):
    return CRYPT.hash(password.encode("utf-8"))


def service(files, clock=None, log=None):
    clock = clock or Clock()
    checker = auth.Checker(CRYPT, files.shadow, files.install)
    lines = log if log is not None else []
    svc = auth.Service(checker, auth.Limiter(clock), clock, clock.sleep, lambda a, r: lines.append(f"{a} {r}"))
    return svc, clock, lines


def check(svc, password, address="203.0.113.7"):
    raw = json.dumps({"op": "check", "address": address, "password": password}).encode()
    return svc.answer(raw)


class TheCheck(unittest.TestCase):
    def test_the_root_password_opens_and_any_other_does_not(self):
        files = Files(root_hash=yescrypt("Root-pass-1"), install_hash=yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "ok"})
        self.assertEqual(check(svc, "Root-pass-2")["result"], "failed")
        self.assertEqual(check(svc, "root-pass-1")["result"], "failed")
        self.assertEqual(check(svc, "Root-pass-1 ")["result"], "failed")

    def test_the_install_password_is_refused_while_root_has_a_password(self):
        files = Files(root_hash=yescrypt("Root-pass-1"), install_hash=yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1")["result"], "failed")

    def test_a_changed_root_password_applies_at_once(self):
        files = Files(root_hash=yescrypt("Old-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Old-pass-1")["result"], "ok")
        files.set_root(yescrypt("New-pass-2"))
        self.assertEqual(check(svc, "Old-pass-1")["result"], "failed")
        self.assertEqual(check(svc, "New-pass-2")["result"], "ok")

    def test_a_locked_or_empty_root_hash_never_matches_and_the_install_password_is_used(self):
        locked = yescrypt("Root-pass-1")
        for root in ("!", "*", "", "!" + locked, "!!", "*" + locked, "!*"):
            files = Files(root_hash=root, install_hash=yescrypt("Install-pass-1"))
            svc, _, _ = service(files)
            self.assertEqual(check(svc, "Root-pass-1")["result"], "failed", root)
            self.assertEqual(check(svc, "")["result"], "failed", root)
            self.assertEqual(check(svc, "Install-pass-1"), {"result": "ok"}, root)

    def test_no_root_line_uses_the_install_password(self):
        files = Files(root_hash=None, install_hash=yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "ok"})

    def test_a_locked_root_and_no_install_hash_is_unavailable_and_counts_nothing(self):
        files = Files(root_hash="!")
        svc, _, _ = service(files)
        for _ in range(10):
            self.assertEqual(check(svc, "anything"), {"result": "unavailable"})
        self.assertEqual(svc.limiter.entries, {})

    def test_a_locked_install_hash_never_matches(self):
        files = Files(root_hash="!", install_hash="!" + yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"})

    def test_an_unreadable_shadow_is_unavailable_never_the_install_password(self):
        files = Files(root_hash=yescrypt("Root-pass-1"), install_hash=yescrypt("Install-pass-1"))
        os.unlink(files.shadow)
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"})
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "unavailable"})

    def test_the_root_line_is_matched_by_name_only(self):
        files = Files(root_hash=None, install_hash=None,
                      other_lines=[f"rootx:{yescrypt('Other-1')}:1::::::", f"xroot:{yescrypt('Other-1')}:1::::::"])
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Other-1"), {"result": "unavailable"})

    def test_a_caddy_bcrypt_hash_from_an_older_runner_server_is_checked_by_the_same_crypt(self):
        files = Files(root_hash="!", install_hash=CADDY_BCRYPT)
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Secret123"), {"result": "ok"})
        self.assertEqual(check(svc, "Secret124")["result"], "failed")

    def test_a_sha512_root_hash_works_too(self):
        files = Files(root_hash=CRYPT.hash(b"Root-pass-1", prefix=b"$6$"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "ok"})

    def test_a_password_with_utf8_works_and_one_with_a_nul_byte_is_a_failure(self):
        files = Files(root_hash=yescrypt("Pässwörd-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Pässwörd-1"), {"result": "ok"})
        self.assertEqual(check(svc, "Pässwörd-1\x00x")["result"], "failed")

    def test_an_oversized_password_is_a_failure_without_hashing(self):
        files = Files(root_hash=yescrypt("Root-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "a" * (auth.MAX_PASSWORD + 1))["result"], "failed")
        self.assertEqual(svc.limiter.entries["203.0.113.7"][0], 1)

    def test_a_hash_is_made_with_yescrypt_and_a_new_salt_each_time(self):
        one, two = yescrypt("Root-pass-1"), yescrypt("Root-pass-1")
        self.assertTrue(one.startswith("$y$"))
        self.assertNotEqual(one, two)
        self.assertTrue(CRYPT.matches(b"Root-pass-1", one))
        self.assertFalse(CRYPT.matches(b"Root-pass-2", one))

    def test_crypt_failure_tokens_never_match(self):
        self.assertFalse(CRYPT.matches(b"*0", "*0"))
        self.assertFalse(CRYPT.matches(b"x", "garbage"))
        self.assertFalse(CRYPT.matches(b"x", "$y$"))


class TheLockout(unittest.TestCase):
    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, self.clock, self.log = service(self.files)

    def test_five_failures_lock_the_address_for_a_minute(self):
        for _ in range(auth.MAX_FAILURES - 1):
            self.assertEqual(check(self.svc, "wrong"), {"result": "failed"})
        self.assertEqual(check(self.svc, "wrong"), {"result": "failed", "retry_after": 60})
        self.assertEqual(check(self.svc, "Root-pass-1"), {"result": "locked", "retry_after": 60})
        self.clock.now += 59
        self.assertEqual(check(self.svc, "Root-pass-1"), {"result": "locked", "retry_after": 1})
        self.clock.now += 1
        self.assertEqual(check(self.svc, "Root-pass-1"), {"result": "ok"})

    def test_a_locked_address_is_refused_without_checking_the_password(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong")
        calls = []
        self.svc.checker.matches = lambda *a: calls.append(a) or True
        self.assertEqual(check(self.svc, "Root-pass-1")["result"], "locked")
        self.assertEqual(calls, [])

    def test_each_failure_after_a_lock_doubles_it_up_to_an_hour(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong")
        locks = []
        for _ in range(9):
            self.clock.now += auth.LOCK_MAX
            locks.append(check(self.svc, "wrong")["retry_after"])
        self.assertEqual(locks, [120, 240, 480, 960, 1920, 3600, 3600, 3600, 3600])

    def test_a_success_starts_the_address_over(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong")
        self.clock.now += 60
        self.assertEqual(check(self.svc, "Root-pass-1"), {"result": "ok"})
        for _ in range(auth.MAX_FAILURES - 1):
            self.assertEqual(check(self.svc, "wrong"), {"result": "failed"})

    def test_an_address_is_forgotten_a_day_after_its_last_failure(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong")
        self.clock.now += auth.FORGET_AFTER + 1
        self.assertEqual(check(self.svc, "wrong"), {"result": "failed"})
        self.assertEqual(self.svc.limiter.entries["203.0.113.7"][0], 1)

    def test_other_addresses_are_not_locked(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong", "203.0.113.7")
        self.assertEqual(check(self.svc, "Root-pass-1", "198.51.100.1"), {"result": "ok"})

    def test_an_ipv6_slash_64_is_one_address_and_mapped_ipv4_is_ipv4(self):
        for i in range(auth.MAX_FAILURES):
            check(self.svc, "wrong", f"2001:db8:1:2::{i + 1:x}")
        self.assertEqual(check(self.svc, "Root-pass-1", "2001:db8:1:2:ffff::1")["result"], "locked")
        self.assertEqual(check(self.svc, "Root-pass-1", "2001:db8:1:3::1")["result"], "ok")
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong", "::ffff:198.51.100.9")
        self.assertEqual(check(self.svc, "Root-pass-1", "198.51.100.9")["result"], "locked")

    def test_an_address_that_is_not_one_is_an_error_and_counts_nothing(self):
        for bad in ("", "x", "203.0.113.7\n", "203.0.113.7, 10.0.0.1", "1" * 100, "fe80::1%eth0"):
            self.assertEqual(check(self.svc, "wrong", bad), {"result": "error"}, bad)
        self.assertEqual(self.svc.limiter.entries, {})

    def test_the_table_of_addresses_is_bounded(self):
        for i in range(auth.MAX_TRACKED + 50):
            self.svc.limiter.failed(f"10.{i // 65536}.{i // 256 % 256}.{i % 256}", self.clock())
        self.assertLessEqual(len(self.svc.limiter.entries), auth.MAX_TRACKED)


class TheGlobalBrake(unittest.TestCase):
    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, self.clock, self.log = service(self.files)

    def fail_from_many(self, n):
        for i in range(n):
            check(self.svc, "wrong", f"198.51.100.{i + 1}")

    def test_no_brake_up_to_the_limit(self):
        self.fail_from_many(auth.GLOBAL_LIMIT)
        self.assertEqual(self.clock.slept, [])
        check(self.svc, "Root-pass-1", "192.0.2.1")
        self.assertEqual(self.clock.slept, [])

    def test_more_failures_than_the_limit_make_every_check_take_the_brake_time(self):
        self.fail_from_many(auth.GLOBAL_LIMIT + 1)
        self.clock.slept.clear()
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "ok"})
        self.assertEqual(len(self.clock.slept), 1)
        self.assertAlmostEqual(self.clock.slept[0], auth.BRAKE_SECONDS)
        check(self.svc, "wrong", "192.0.2.2")
        self.assertEqual(len(self.clock.slept), 2)

    def test_a_locked_address_is_answered_at_once_even_with_the_brake_on(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong", "192.0.2.9")
        self.fail_from_many(auth.GLOBAL_LIMIT + 1)
        self.clock.slept.clear()
        self.assertEqual(check(self.svc, "wrong", "192.0.2.9")["result"], "locked")
        self.assertEqual(self.clock.slept, [])

    def test_the_brake_ends_when_the_failures_leave_the_window(self):
        self.fail_from_many(auth.GLOBAL_LIMIT + 1)
        self.clock.now += auth.GLOBAL_WINDOW + 1
        self.clock.slept.clear()
        check(self.svc, "Root-pass-1", "192.0.2.1")
        self.assertEqual(self.clock.slept, [])

    def test_one_address_alone_cannot_turn_the_brake_on(self):
        for _ in range(200):
            check(self.svc, "wrong", "192.0.2.66")
        self.clock.slept.clear()
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "ok"})
        self.assertEqual(self.clock.slept, [])


class TheProtocol(unittest.TestCase):
    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, self.clock, self.log = service(self.files)

    def test_ping_answers_pong_and_checks_nothing(self):
        self.assertEqual(self.svc.answer(b'{"op": "ping"}'), {"result": "pong"})

    def test_malformed_requests_are_errors(self):
        for raw in (b"", b"not json", b"[]", b'"x"', b"{}", b'{"op": "other"}', b'{"op": "check"}',
                    b'{"op": "check", "address": "203.0.113.7"}',
                    b'{"op": "check", "address": "203.0.113.7", "password": 1}',
                    b'{"op": "check", "address": 1, "password": "x"}',
                    b'{"op": "check", "address": "203.0.113.7", "password": "x", "extra": 1}',
                    b'{"op": "ping", "x": 1}', b"\xff\xfe", b'{"op": "check", "address": "203.0.113.7", "password": "\\ud800"}'):
            got = self.svc.answer(raw)
            if raw.endswith(b'"\\ud800"}'):
                # A lone surrogate cannot be the password; it counts as a wrong one.
                self.assertEqual(got, {"result": "failed"})
            else:
                self.assertEqual(got, {"result": "error"}, raw)

    def test_the_log_has_the_address_and_the_result_only(self):
        check(self.svc, "Root-pass-1")
        check(self.svc, "Wrong-pass-9")
        self.assertEqual(self.log, ["203.0.113.7 ok", "203.0.113.7 failed"])
        for line in self.log:
            self.assertNotIn("pass", line)


class TheSocket(unittest.TestCase):
    """The real accept loop on a unix socket in a temp dir."""

    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, _, self.log = service(self.files, clock=Clock())
        self.path = os.path.join(tempfile.mkdtemp(), "auth.sock")
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.path)
        self.listener.listen(8)
        self.thread = threading.Thread(target=auth.serve, args=(self.listener, self.svc), daemon=True)
        self.thread.start()

    def tearDown(self):
        self.listener.close()

    def raw(self, data, shut=True):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(10)
            s.connect(self.path)
            s.sendall(data)
            if shut:
                s.shutdown(socket.SHUT_WR)
            return s.recv(4096)

    def test_a_check_and_a_ping_over_the_socket(self):
        req = json.dumps({"op": "check", "address": "203.0.113.7", "password": "Root-pass-1"}).encode() + b"\n"
        self.assertEqual(json.loads(self.raw(req)), {"result": "ok"})
        self.assertEqual(json.loads(self.raw(b'{"op":"ping"}\n')), {"result": "pong"})
        self.assertEqual(auth.ask(self.path, {"op": "ping"}), {"result": "pong"})

    def test_an_oversized_request_is_refused_and_the_service_goes_on(self):
        big = b'{"op":"ping","x":"' + b"a" * (auth.MAX_REQUEST + 10) + b'"}\n'
        self.assertEqual(json.loads(self.raw(big)), {"result": "error"})
        self.assertEqual(auth.ask(self.path, {"op": "ping"}), {"result": "pong"})

    def test_a_client_that_stalls_is_dropped_and_the_next_one_is_answered(self):
        old = auth.READ_TIMEOUT
        auth.READ_TIMEOUT = 0.5
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
                s.connect(self.path)
                s.sendall(b'{"op":')
                start = time.monotonic()
                self.assertEqual(auth.ask(self.path, {"op": "ping"}, timeout=10), {"result": "pong"})
                self.assertLess(time.monotonic() - start, 5)
        finally:
            auth.READ_TIMEOUT = old

    def test_a_client_that_hangs_up_does_not_stop_the_service(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.connect(self.path)
        self.assertEqual(auth.ask(self.path, {"op": "ping"}), {"result": "pong"})


class TheCommandLine(unittest.TestCase):
    def run_auth(self, *args, stdin=b""):
        return subprocess.run([sys.executable, "-I", "-B", AUTH_PY, *args], input=stdin, capture_output=True,
                              timeout=60)

    def test_hash_reads_the_password_from_stdin_and_prints_a_yescrypt_hash(self):
        out = self.run_auth("hash", stdin=b"Install-pass-1")
        self.assertEqual(out.returncode, 0, out.stderr)
        h = out.stdout.decode().strip()
        self.assertTrue(h.startswith("$y$"))
        self.assertTrue(CRYPT.matches(b"Install-pass-1", h))
        self.assertNotIn(b"Install-pass-1", out.stdout + out.stderr)

    def test_hash_refuses_an_empty_password_a_nul_byte_or_an_oversized_one(self):
        for bad in (b"", b"a\x00b", b"a" * (auth.MAX_PASSWORD + 1)):
            out = self.run_auth("hash", stdin=bad)
            self.assertNotEqual(out.returncode, 0)
            self.assertEqual(out.stdout, b"")

    def test_serve_and_ping_on_a_socket_path(self):
        files = Files(root_hash=yescrypt("Root-pass-1"))
        path = os.path.join(tempfile.mkdtemp(), "auth.sock")
        proc = subprocess.Popen([sys.executable, "-I", "-B", AUTH_PY, "serve", "--listen", path, "--shadow",
                                 files.shadow, "--install-hash", files.install], stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if os.path.exists(path):
                    break
                time.sleep(0.05)
            out = self.run_auth("ping", "--socket", path)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(auth.ask(path, {"op": "check", "address": "203.0.113.7", "password": "Root-pass-1"}),
                             {"result": "ok"})
        finally:
            proc.terminate()
            _, err = proc.communicate(timeout=10)
        self.assertNotIn(b"Root-pass-1", err)
        self.assertIn(b"203.0.113.7 ok", err)

    def test_ping_fails_without_a_service(self):
        out = self.run_auth("ping", "--socket", os.path.join(tempfile.mkdtemp(), "none.sock"))
        self.assertNotEqual(out.returncode, 0)


if __name__ == "__main__":
    unittest.main()
