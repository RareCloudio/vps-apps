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
        # The note that root has had a password (auth.SEEN), in the service's state directory.
        self.seen = os.path.join(self.dir, "state", "root-had-password")
        os.mkdir(os.path.dirname(self.seen))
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
    checker = auth.Checker(CRYPT, files.shadow, files.install, seen=files.seen)
    lines = log if log is not None else []
    svc = auth.Service(checker, auth.Limiter(clock), clock, lambda a, r: lines.append(f"{a} {r}"))
    return svc, clock, lines


def check(svc, password, address="203.0.113.7"):
    """The answer to one check. The fingerprint of an "ok" is checked for its shape and left out, so
    a test compares the rest; the tests of the fingerprint itself call svc.answer."""
    raw = json.dumps({"op": "check", "address": address, "password": password}).encode()
    answer = svc.answer(raw)
    if answer.get("result") == "ok":
        assert auth.FINGERPRINT.fullmatch(answer.pop("fingerprint"))
    return answer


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

    def test_a_root_with_no_hash_at_all_falls_back_to_the_install_password(self):
        for root in ("!", "*", "", "!!", "!*", "*!"):
            files = Files(root_hash=root, install_hash=yescrypt("Install-pass-1"))
            svc, _, _ = service(files)
            self.assertEqual(check(svc, "Root-pass-1")["result"], "failed", root)
            self.assertEqual(check(svc, "")["result"], "failed", root)
            self.assertEqual(check(svc, "Install-pass-1"), {"result": "ok"}, root)

    def test_a_locked_root_password_opens_nothing_and_never_brings_back_the_install_password(self):
        # passwd -l and usermod -L put "!" in front of the hash; "*" in front is locked too.
        hashed = yescrypt("Root-pass-1")
        for root in ("!" + hashed, "*" + hashed, "!!" + hashed, "!" + CRYPT.hash(b"Root-pass-1", prefix=b"$6$"),
                     "*LK*", "!abJnggxhB/yWI"):
            files = Files(root_hash=root, install_hash=yescrypt("Install-pass-1"))
            svc, _, _ = service(files)
            for password in ("Install-pass-1", "Root-pass-1", "wrong"):
                self.assertEqual(check(svc, password), {"result": "unavailable"}, (root, password))
            self.assertEqual(svc.limiter.entries, {}, root)

    def test_a_root_hash_of_a_method_this_libcrypt_does_not_know_is_unavailable_and_counts_nothing(self):
        for root in ("$unknown$salt$hash", "$9$abc", "garbage", "$y$"):
            files = Files(root_hash=root, install_hash=yescrypt("Install-pass-1"))
            svc, _, _ = service(files)
            for _ in range(auth.MAX_FAILURES + 1):
                self.assertEqual(check(svc, "anything"), {"result": "unavailable"}, root)
            self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"}, root)
            self.assertEqual(svc.limiter.entries, {}, root)
            self.assertEqual(len(svc.limiter.recent), 0, root)

    def test_an_expired_account_or_password_opens_nothing_and_counts_nothing(self):
        hashed = yescrypt("Root-pass-1")
        today = 20000
        # name:hash:last change:min:max:warn:inactive:expire (days since 1970, shadow(5))
        cases = {
            "the account expired today": f"root:{hashed}:19000:0:99999:7::20000:",
            "the account expired long ago": f"root:{hashed}:19000:0:99999:7::1:",
            "the password must be changed (last change 0)": f"root:{hashed}:0:0:99999:7:::",
            "the password is older than its maximum age": f"root:{hashed}:19000:0:90:7:::",
            # pam_unix 1.6.0 and later: passed >= sp_max asks for a new password (passverify.c).
            "the password reached its maximum age today": f"root:{hashed}:19910:0:90:7:::",
            "the password is past its inactive days": f"root:{hashed}:19000:0:90:7:30::",
        }
        for name, line in cases.items():
            files = Files(root_hash=None, install_hash=yescrypt("Install-pass-1"), other_lines=[line])
            svc, _, _ = service(files)
            svc.checker.today = lambda: today
            for password in ("Root-pass-1", "Install-pass-1", "wrong"):
                self.assertEqual(check(svc, password), {"result": "expired"}, (name, password))
            self.assertEqual(svc.limiter.entries, {}, name)
        not_expired = {
            "no dates at all": f"root:{hashed}::::::::",
            "the account expires tomorrow": f"root:{hashed}:19000:0:99999:7::20001:",
            "a maximum age not reached": f"root:{hashed}:19950:0:90:7:::",
            "a maximum age reached tomorrow": f"root:{hashed}:19911:0:90:7:::",
            "Ubuntu's defaults": f"root:{hashed}:19000:0:99999:7:::",
        }
        for name, line in not_expired.items():
            files = Files(root_hash=None, other_lines=[line])
            svc, _, _ = service(files)
            svc.checker.today = lambda: today
            self.assertEqual(check(svc, "Root-pass-1"), {"result": "ok"}, name)

    def test_dates_that_are_not_day_counts_are_unavailable(self):
        files = Files(root_hash=None, other_lines=[f"root:{yescrypt('Root-pass-1')}:x:0:99999:7:::"])
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "unavailable"})

    def test_root_state_names_each_case(self):
        hashed = yescrypt("Root-pass-1")
        for line, want in ((f"root:{hashed}:19000:0:99999:7:::", "usable"), ("root:!:19000::::::", "none"),
                           ("root::19000::::::", "none"),
                           (f"root:!{hashed}:19000::::::", "locked"), (f"root:{hashed}:0::::::", "expired")):
            files = Files(root_hash=None, other_lines=[line])
            checker = auth.Checker(CRYPT, files.shadow, files.install, today=lambda: 20000)
            self.assertEqual(checker.root_state()[0], want, line)
        # No root line at all is a broken shadow file, not a root without a password: fail closed.
        files = Files(root_hash=None, other_lines=["daemon:*:1::::::"])
        with self.assertRaises(ValueError):
            auth.Checker(CRYPT, files.shadow, files.install).root_state()

    def test_no_root_line_is_unavailable_never_the_install_password(self):
        files = Files(root_hash=None, install_hash=yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"})
        self.assertEqual(svc.limiter.entries, {})

    def test_once_root_had_a_password_the_install_password_never_comes_back(self):
        files = Files(root_hash="!", install_hash=yescrypt("Install-pass-1"))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "ok"})
        self.assertFalse(os.path.exists(files.seen))
        files.set_root(yescrypt("Root-pass-1"))
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "ok"})
        self.assertEqual(os.stat(files.seen).st_mode & 0o777, 0o600)
        # passwd -d root, or a hash removed by hand: the install password stays refused, also after a
        # restart of the service, which reads the note again.
        for root in ("", "!", "*"):
            files.set_root(root)
            self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"}, root)
            restarted, _, _ = service(files)
            self.assertEqual(check(restarted, "Install-pass-1"), {"result": "unavailable"}, root)

    def test_a_locked_or_expired_root_password_counts_as_one_root_had(self):
        hashed = yescrypt("Root-pass-1")
        for line in (f"root:!{hashed}:19000::::::", f"root:{hashed}:0::::::"):
            files = Files(root_hash=None, install_hash=yescrypt("Install-pass-1"), other_lines=[line])
            svc, _, _ = service(files)
            check(svc, "Install-pass-1")
            files.set_root("!")
            self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"}, line)

    def test_a_note_that_cannot_be_written_is_kept_in_memory_and_one_that_cannot_be_read_counts_as_there(self):
        files = Files(root_hash=yescrypt("Root-pass-1"), install_hash=yescrypt("Install-pass-1"))
        files.seen = os.path.join(files.dir, "no-such-dir", "root-had-password")
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Root-pass-1"), {"result": "ok"})
        files.set_root("!")
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"})
        # A path under a file cannot be told missing: fail closed.
        files = Files(root_hash="!", install_hash=yescrypt("Install-pass-1"))
        open(os.path.join(files.dir, "afile"), "w").close()
        files.seen = os.path.join(files.dir, "afile", "root-had-password")
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "Install-pass-1"), {"result": "unavailable"})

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
        calls = []
        real = svc.checker.matches
        svc.checker.matches = lambda *a: calls.append(a) or real(*a)
        self.assertEqual(check(svc, "a" * (auth.MAX_PASSWORD + 1))["result"], "failed")
        self.assertEqual(calls, [])
        self.assertEqual(svc.limiter.entries["203.0.113.7"][0], 1)

    def test_the_longest_password_is_511_bytes_the_most_libxcrypt_takes(self):
        # libxcrypt refuses a passphrase of CRYPT_MAX_PASSPHRASE_SIZE (512) bytes or more.
        self.assertEqual(auth.MAX_PASSWORD, 511)
        with self.assertRaises(RuntimeError):
            CRYPT.hash(b"a" * 512)
        files = Files(root_hash=CRYPT.hash(b"a" * 511))
        svc, _, _ = service(files)
        self.assertEqual(check(svc, "a" * 511), {"result": "ok"})
        self.assertEqual(check(svc, "a" * 512), {"result": "failed"})
        # Two bytes a character: 256 of them are 512 bytes.
        self.assertEqual(check(svc, "\u00e9" * 256), {"result": "failed"})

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
    """The brake's tiers and its gate, on the fake clock. The password check is faked here (the right
    password is Root-pass-1), so a day of guesses runs in a moment; TheCheck covers the real crypt."""

    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, self.clock, self.log = service(self.files)
        self.crypts = []
        self.svc.checker.matches = lambda password, stored: self.crypts.append(password) or password == b"Root-pass-1"
        self.n = 0

    def address(self):
        """A new address each time, as an attacker with many of them sends."""
        self.n += 1
        return f"10.{self.n // 65536}.{self.n // 256 % 256}.{self.n % 256}"

    def fail_from_many(self, n):
        for _ in range(n):
            self.assertEqual(check(self.svc, "wrong", self.address())["result"], "failed")

    def test_the_tiers_are_one_block_of_constants_strongest_first(self):
        self.assertEqual(auth.BRAKE, ((500, 86400, 30), (100, 3600, 10), (20, 600, 3)))

    def test_no_brake_up_to_twenty_failures_in_ten_minutes(self):
        self.fail_from_many(20)
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "ok"})
        self.assertEqual(check(self.svc, "wrong", self.address())["result"], "failed")

    def test_past_twenty_failures_one_password_is_checked_every_three_seconds(self):
        self.fail_from_many(21)
        before = len(self.crypts)
        # Asked before it is due: answered at once, without crypt and without counting.
        for _ in range(5):
            self.assertEqual(check(self.svc, "wrong", self.address()), {"result": "busy", "retry_after": 3})
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "busy", "retry_after": 3})
        self.assertEqual(len(self.crypts), before)
        self.assertEqual(len(self.svc.limiter.recent), 21)
        self.clock.now += 2
        self.assertEqual(check(self.svc, "wrong", self.address()), {"result": "busy", "retry_after": 1})
        self.clock.now += 1
        self.assertEqual(check(self.svc, "wrong", self.address())["result"], "failed")
        self.assertEqual(check(self.svc, "wrong", self.address()), {"result": "busy", "retry_after": 3})
        self.assertIn("10.0.0.22 busy", self.log)
        self.assertIn("10.0.0.28 failed", self.log)
        self.assertEqual(self.log[-1], "10.0.0.29 busy")

    def test_the_right_password_is_checked_when_due_and_does_not_hold_back_the_next(self):
        self.fail_from_many(21)
        self.clock.now += 3
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "ok"})
        # A success is no guess for an attacker to repeat: the next check is due at once.
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.2"), {"result": "ok"})

    def attack(self, seconds):
        """An attacker who sends a wrong password from a new address whenever one is due, for this
        many seconds of the fake clock. Returns the number of passwords checked."""
        end = self.clock.now + seconds
        checked = 0
        while self.clock.now < end:
            answer = check(self.svc, "wrong", self.address())
            if answer["result"] == "busy":
                self.clock.now += answer["retry_after"]
            else:
                self.assertEqual(answer["result"], "failed")
                checked += 1
        return checked

    def test_the_brake_climbs_to_ten_then_thirty_seconds_under_a_sustained_attack(self):
        self.fail_from_many(21)
        spacing = []
        for _ in range(600):
            start = self.clock.now
            while check(self.svc, "wrong", self.address())["result"] == "busy":
                self.clock.now += 1
            spacing.append(self.clock.now - start)
        # 3 seconds until more than 100 failures in the hour, 10 until more than 500 in the day, then 30.
        self.assertEqual(set(spacing[:80]), {3})
        self.assertEqual(set(spacing[80:480]), {10})
        self.assertEqual(set(spacing[480:]), {30})

    def test_the_worst_case_is_about_3250_guesses_the_first_day_and_2880_a_day_after(self):
        first = self.attack(24 * 3600)
        second = self.attack(24 * 3600)
        self.assertLessEqual(first, 3250)
        self.assertGreater(first, 3200)
        self.assertLessEqual(second, 2881)
        self.assertGreater(second, 2870)

    def test_a_locked_address_is_answered_at_once_even_with_the_brake_on(self):
        for _ in range(auth.MAX_FAILURES):
            check(self.svc, "wrong", "192.0.2.9")
        self.fail_from_many(16)
        before = len(self.crypts)
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.9")["result"], "locked")
        self.assertEqual(len(self.crypts), before)

    def test_the_brake_ends_when_the_failures_leave_the_window(self):
        self.fail_from_many(21)
        self.clock.now += 600
        self.assertEqual(check(self.svc, "wrong", self.address())["result"], "failed")
        self.assertEqual(check(self.svc, "wrong", self.address())["result"], "failed")

    def test_one_address_alone_cannot_turn_the_brake_on(self):
        for _ in range(200):
            check(self.svc, "wrong", "192.0.2.66")
        self.assertEqual(len(self.svc.limiter.recent), auth.MAX_FAILURES)
        self.assertEqual(check(self.svc, "Root-pass-1", "192.0.2.1"), {"result": "ok"})
        self.assertEqual(self.svc.limiter.brake(self.clock.now), 0)


class TheTrustedAddress(unittest.TestCase):
    """An address that logged in within TRUST_FOR skips the global brake, so an attack from many
    addresses cannot keep the owner out. Its own limit stays, and one wrong password ends the trust."""

    OWNER = "192.0.2.1"

    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"))
        self.svc, self.clock, self.log = service(self.files)
        self.svc.checker.matches = lambda password, stored: password == b"Root-pass-1"

    def attack(self, seconds, owner_at=(), newcomer_at=()):
        """200 attacker addresses, one wrong password every 0.1 seconds of the fake clock between them
        (10 a second), for this many seconds. At the offsets in owner_at the owner logs in from OWNER,
        and at those in newcomer_at someone with the right password from a new address. Returns the
        attacker's checked passwords and every answer the owner and the newcomers got."""
        start, step = self.clock.now, 0
        checked, owner, newcomer = 0, [], []
        owner_at, newcomer_at = list(owner_at), list(newcomer_at)
        while self.clock.now < start + seconds:
            # The attacker asks first in each tenth of a second, so it takes every turn that is due.
            answer = check(self.svc, "wrong", f"10.0.0.{step % 200 + 1}")
            if answer["result"] == "failed":
                checked += 1
            step += 1
            while owner_at and self.clock.now >= start + owner_at[0]:
                owner_at.pop(0)
                before = self.svc.limiter.next_check
                owner.append(check(self.svc, "Root-pass-1", self.OWNER))
                self.assertEqual(self.svc.limiter.next_check, before)
            while newcomer_at and self.clock.now >= start + newcomer_at[0]:
                newcomer_at.pop(0)
                newcomer.append(check(self.svc, "Root-pass-1", f"198.51.100.{len(newcomer) + 1}"))
            self.clock.now += 0.1
        return checked, owner, newcomer

    def test_the_owner_gets_in_at_once_during_an_attack_from_200_addresses(self):
        self.assertEqual(check(self.svc, "Root-pass-1", self.OWNER), {"result": "ok"})
        # Every login of the owner during two hours of attack is ok on the first try, also after the
        # page session ended (a later login from the same address).
        _, owner, newcomer = self.attack(2 * 3600, owner_at=range(300, 7200, 600), newcomer_at=range(301, 7200, 600))
        self.assertEqual(len(owner), 12)
        self.assertEqual(owner, [{"result": "ok"}] * 12)
        # A first-time visitor with the right password is told to wait: the attacker took the turn.
        self.assertTrue(all(a["result"] == "busy" for a in newcomer), newcomer)
        self.assertEqual(list(self.svc.limiter.trusted), [self.OWNER])

    def test_the_attacker_gets_no_more_checks_for_the_owners_logins(self):
        alone, _, _ = self.attack(3600)
        self.setUp()
        check(self.svc, "Root-pass-1", self.OWNER)
        with_owner, owner, _ = self.attack(3600, owner_at=range(60, 3600, 60))
        self.assertEqual(owner, [{"result": "ok"}] * 59)
        self.assertEqual(with_owner, alone)

    def test_a_wrong_password_from_a_trusted_address_ends_its_trust_and_its_own_limit_stays(self):
        self.assertEqual(check(self.svc, "Root-pass-1", self.OWNER), {"result": "ok"})
        for i in range(21):
            check(self.svc, "wrong", f"10.0.0.{i + 1}")
        self.assertEqual(check(self.svc, "wrong", "10.0.1.1")["result"], "busy")
        # Someone behind the owner's address (the same NAT) gets one check past the brake, without
        # moving the brake's period, and is then braked like anyone else.
        before = self.svc.limiter.next_check
        self.assertEqual(check(self.svc, "wrong", self.OWNER), {"result": "failed"})
        self.assertEqual(self.svc.limiter.next_check, before)
        self.assertEqual(check(self.svc, "wrong", self.OWNER)["result"], "busy")
        self.assertEqual(check(self.svc, "Root-pass-1", self.OWNER)["result"], "busy")
        self.assertEqual(self.svc.limiter.trusted, {})
        # The address's own limit holds whether it is trusted or not.
        self.svc.limiter.succeeded(self.OWNER, self.clock())
        for _ in range(auth.MAX_FAILURES):
            self.svc.limiter.trusted[self.OWNER] = self.clock()
            check(self.svc, "wrong", self.OWNER)
        self.svc.limiter.trusted[self.OWNER] = self.clock()
        self.assertEqual(check(self.svc, "Root-pass-1", self.OWNER)["result"], "locked")

    def test_trust_lasts_30_days_holds_1000_addresses_oldest_out_and_ends_with_a_restart(self):
        self.assertEqual(auth.TRUST_FOR, 30 * 86400)
        self.assertEqual(auth.MAX_TRUSTED, 1000)
        limiter = self.svc.limiter
        limiter.succeeded(self.OWNER, self.clock())
        self.clock.now += auth.TRUST_FOR
        self.assertTrue(limiter.is_trusted(self.OWNER, self.clock()))
        self.clock.now += 1
        self.assertFalse(limiter.is_trusted(self.OWNER, self.clock()))
        for i in range(auth.MAX_TRUSTED + 5):
            limiter.succeeded(f"10.1.{i // 256}.{i % 256}", self.clock())
        self.assertEqual(len(limiter.trusted), auth.MAX_TRUSTED)
        self.assertFalse(limiter.is_trusted("10.1.0.0", self.clock()))
        self.assertTrue(limiter.is_trusted("10.1.3.236", self.clock()))
        # An IPv6 address is trusted by its /64, the key the limit counts.
        limiter.succeeded(auth.Limiter.key("2001:db8:1:2::1"), self.clock())
        self.assertTrue(limiter.is_trusted(auth.Limiter.key("2001:db8:1:2::ff"), self.clock()))
        self.assertFalse(auth.Limiter(self.clock).is_trusted(self.OWNER, self.clock()))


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


class TheFingerprint(unittest.TestCase):
    """A login's fingerprint, and the session op a page asks with it."""

    def setUp(self):
        self.files = Files(root_hash=yescrypt("Root-pass-1"), install_hash=yescrypt("Install-pass-1"))
        self.svc, self.clock, self.log = service(self.files)

    def login(self, password="Root-pass-1"):
        raw = json.dumps({"op": "check", "address": "203.0.113.7", "password": password}).encode()
        answer = self.svc.answer(raw)
        self.assertEqual(answer["result"], "ok")
        return answer["fingerprint"]

    def session(self, fingerprint):
        return self.svc.answer(json.dumps({"op": "session", "fingerprint": fingerprint}).encode())

    def test_the_fingerprint_is_no_hash_and_stays_the_same_while_root_hash_does(self):
        fp = self.login()
        self.assertRegex(fp, r"^[0-9a-f]{64}$")
        with open(self.files.shadow, encoding="ascii") as f:
            self.assertNotIn(fp, f.read())
        self.assertEqual(self.login(), fp)
        self.assertEqual(self.session(fp), {"result": "valid"})

    def test_a_changed_root_password_ends_the_session_even_back_to_the_same_password(self):
        fp = self.login()
        self.files.set_root(yescrypt("Root-pass-1"))
        self.assertEqual(self.session(fp), {"result": "ended"})
        self.assertNotEqual(self.login(), fp)

    def test_a_locked_or_removed_root_password_ends_the_session(self):
        fp = self.login()
        with open(self.files.shadow, encoding="ascii") as f:
            line = [x for x in f.read().splitlines() if x.startswith("root:")][0]
        self.files.set_root("!" + line.split(":")[1])
        self.assertEqual(self.session(fp), {"result": "ended"})
        # Removed: nothing opens the page, not even the install password (root has had one).
        self.files.set_root("")
        self.assertEqual(self.session(fp), {"result": "ended"})
        self.assertEqual(check(self.svc, "Install-pass-1"), {"result": "unavailable"})
        self.files.set_root(yescrypt("Root-pass-2"))
        fp2 = self.login("Root-pass-2")
        self.assertNotEqual(fp2, fp)
        self.assertEqual(self.session(fp), {"result": "ended"})

    def test_another_service_process_has_another_key_so_its_fingerprints_do_not_match(self):
        fp = self.login()
        other, _, _ = service(self.files)
        self.assertEqual(other.answer(json.dumps({"op": "session", "fingerprint": fp}).encode()), {"result": "ended"})

    def test_an_unreadable_shadow_ends_the_session(self):
        fp = self.login()
        os.unlink(self.files.shadow)
        self.assertEqual(self.session(fp), {"result": "ended"})

    def test_the_session_op_checks_no_password_counts_nothing_and_takes_only_a_fingerprint(self):
        for raw in (b'{"op": "session"}', b'{"op": "session", "fingerprint": 1}',
                    b'{"op": "session", "fingerprint": "abc"}', b'{"op": "session", "fingerprint": "' + b"A" * 64 + b'"}',
                    b'{"op": "session", "fingerprint": "' + b"a" * 64 + b'", "password": "x"}'):
            self.assertEqual(self.svc.answer(raw), {"result": "error"}, raw)
        calls = []
        self.svc.checker.matches = lambda *a: calls.append(a)
        for _ in range(50):
            self.assertEqual(self.session("a" * 64), {"result": "ended"})
        self.assertEqual(calls, [])
        self.assertEqual(self.svc.limiter.entries, {})
        self.assertEqual(self.log, [])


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
        self.assertEqual(json.loads(self.raw(req))["result"], "ok")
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

    def test_a_check_whose_client_hung_up_before_its_turn_is_dropped_unchecked(self):
        calls = []
        real = self.svc.checker.matches
        self.svc.checker.matches = lambda *a: calls.append(a) or real(*a)
        old = auth.READ_TIMEOUT
        auth.READ_TIMEOUT = 1
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stall:
                # The service is busy with a client that stalls...
                stall.connect(self.path)
                stall.sendall(b'{"op":')
                time.sleep(0.2)
                # ...while one sends a check and gives up waiting.
                with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as gone:
                    gone.connect(self.path)
                    gone.sendall(json.dumps({"op": "check", "address": "203.0.113.8", "password": "wrong"}).encode() + b"\n")
                # A client that only shut down its writing side still gets its answer.
                req = json.dumps({"op": "check", "address": "203.0.113.9", "password": "wrong"}).encode() + b"\n"
                self.assertEqual(json.loads(self.raw(req))["result"], "failed")
        finally:
            auth.READ_TIMEOUT = old
        self.assertEqual(len(calls), 1)
        self.assertNotIn("203.0.113.8", self.svc.limiter.entries)
        self.assertNotIn("203.0.113.8 failed", self.log)
        self.assertIn("203.0.113.9 failed", self.log)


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
        for bad in (b"", b"a\x00b", b"a" * 512):
            out = self.run_auth("hash", stdin=bad)
            self.assertNotEqual(out.returncode, 0)
            self.assertEqual(out.stdout, b"")
        out = self.run_auth("hash", stdin=b"a" * 511)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue(CRYPT.matches(b"a" * 511, out.stdout.decode().strip()))

    def test_serve_and_ping_on_a_socket_path(self):
        files = Files(root_hash=yescrypt("Root-pass-1"))
        path = os.path.join(tempfile.mkdtemp(), "auth.sock")
        proc = subprocess.Popen([sys.executable, "-I", "-B", AUTH_PY, "serve", "--listen", path, "--shadow",
                                 files.shadow, "--install-hash", files.install, "--seen", files.seen],
                                stderr=subprocess.PIPE)
        try:
            for _ in range(100):
                if os.path.exists(path):
                    break
                time.sleep(0.05)
            out = self.run_auth("ping", "--socket", path)
            self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(auth.ask(path, {"op": "check", "address": "203.0.113.7", "password": "Root-pass-1"})["result"],
                             "ok")
        finally:
            proc.terminate()
            _, err = proc.communicate(timeout=10)
        self.assertNotIn(b"Root-pass-1", err)
        self.assertIn(b"203.0.113.7 ok", err)

    def test_ping_fails_without_a_service(self):
        out = self.run_auth("ping", "--socket", os.path.join(tempfile.mkdtemp(), "none.sock"))
        self.assertNotEqual(out.returncode, 0)

    def test_root_state_prints_what_the_install_decides_the_fallback_on(self):
        hashed = yescrypt("Root-pass-1")
        for root, want in ((hashed, "usable"), ("!", "none"), ("", "none"), ("*", "none"), ("!" + hashed, "locked")):
            files = Files(root_hash=root)
            out = self.run_auth("root-state", "--shadow", files.shadow)
            self.assertEqual((out.returncode, out.stdout.decode().strip()), (0, want), root)
        out = self.run_auth("root-state", "--shadow", os.path.join(tempfile.mkdtemp(), "none"))
        self.assertEqual(out.stdout.decode().strip(), "unreadable")
        # A shadow file without a root line is no reason to keep an install password.
        out = self.run_auth("root-state", "--shadow", Files(root_hash=None).shadow)
        self.assertEqual(out.stdout.decode().strip(), "unreadable")


if __name__ == "__main__":
    unittest.main()
