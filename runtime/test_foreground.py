#!/usr/bin/env python3
"""Unit tests for bringing GDM's autologin session to the front (#104).

No GDM, no logind, no root: GDM's config is a fixture file named through
DC_GDM_CONFIG, and logind is a fake command runner that answers `loginctl` the
way systemd does. The clock and sleep are fakes too, so the 300 s deadline costs
nothing.
Run: python3 runtime/test_foreground.py
"""
import contextlib
import io
import os
import sys
import tempfile
import unittest
from types import SimpleNamespace
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dreamconnect_foreground as fg  # noqa: E402

# Byte for byte what accountsservice writes to custom.conf when GNOME Settings >
# Users turns automatic login on. The run before this one read it as off (#104).
ACCOUNTSSERVICE_CONF = "[daemon]\nAutomaticLoginEnable=True\nAutomaticLogin=alice\n"


def conf(enable, user="alice"):
    return f"[daemon]\nAutomaticLoginEnable={enable}\nAutomaticLogin={user}\n"


class FakeLogind:
    """`loginctl` with one session whose state moves as the test says.

    `states` is the session's State at each successive poll; past the end the
    last one holds. `None` means the session does not exist yet. A successful
    activate moves it to `active` from the next poll on, unless `sticky` (GDM
    keeping the greeter in front).
    """

    def __init__(self, states, user="alice", activate_rc=0, sticky=False,
                 klass="user", type="wayland", seat="seat0"):  # noqa: A002
        self.states, self.user, self.activate_rc = list(states), user, activate_rc
        self.sticky, self.klass, self.type, self.seat = sticky, klass, type, seat
        self.polls, self.activated, self.calls = 0, False, []

    def state(self):
        if self.activated and not self.sticky:
            return "active"
        return self.states[min(self.polls - 1, len(self.states) - 1)]

    def __call__(self, argv):
        self.calls.append(argv)
        ok = SimpleNamespace(returncode=0, stdout="", stderr="")
        if argv[:2] == ["loginctl", "list-sessions"]:
            self.polls += 1
            # The backstage account's own session is always there, and is never
            # the one to touch.
            ok.stdout = "c1 990 screenconnect - manager-early\n"
            if self.state() is not None:
                ok.stdout += f"7 1000 {self.user} seat0 tty2\n"
            return ok
        if argv[:2] == ["loginctl", "show-session"]:
            blocks = ["Id=c1\nName=screenconnect\nClass=manager-early\nType=unspecified\n"
                      "State=active\nSeat=\n"]
            if self.state() is not None:
                blocks.append(f"Id=7\nName={self.user}\nClass={self.klass}\n"
                              f"Type={self.type}\nState={self.state()}\nSeat={self.seat}\n")
            ok.stdout = "\n".join(blocks)
            return ok
        if argv[:2] == ["loginctl", "activate"]:
            if self.activate_rc == 0:
                self.activated = True
                return ok
            return SimpleNamespace(returncode=self.activate_rc, stdout="",
                                   stderr="Failed to activate session: Access denied")
        raise AssertionError(f"unexpected command {argv}")

    def activations(self):
        return [c for c in self.calls if c[:2] == ["loginctl", "activate"]]


class FakeClock:
    def __init__(self):
        self.now = 0.0

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.now += seconds


class ForegroundCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.conf_path = os.path.join(self.tmp.name, "custom.conf")

    def write_conf(self, text):
        with open(self.conf_path, "w") as f:
            f.write(text)

    def run_main(self, text, logind):
        """activate() as the unit runs it, against a fixture config: (exit, log)."""
        if text is not None:
            self.write_conf(text)
        clock = FakeClock()
        err = io.StringIO()
        with mock.patch.dict(os.environ, {"DC_GDM_CONFIG": self.conf_path}), \
                contextlib.redirect_stderr(err):
            rc = fg.activate(run=logind, sleep=clock.sleep, clock=clock)
        return rc, err.getvalue(), clock

    def autologin_is_on(self):
        """Whether activate() acts on the config already written: it activates
        alice's online session. Through the entry, so the decision is tested
        where it is made rather than in a helper the entry might stop calling."""
        logind = FakeLogind(["online"])
        self.run_main(None, logind)
        return bool(logind.activations())


class TestGdmConfigIsReadTheWayGdmReadsIt(ForegroundCase):
    def test_the_accountsservice_written_file_counts_as_autologin_on(self):
        # The defect that stopped the previous run: `True`, capital T, is what
        # GNOME Settings produces, and it must activate the session.
        logind = FakeLogind(["online"])
        rc, _, _ = self.run_main(ACCOUNTSSERVICE_CONF, logind)
        self.assertEqual(rc, 0)
        self.assertEqual(logind.activations(), [["loginctl", "activate", "7"]])

    def test_true_in_any_case_and_one_count_as_on(self):
        for value in ("true", "TRUE", "True", "tRuE", "1"):
            with self.subTest(value=value):
                self.write_conf(conf(value))
                self.assertTrue(self.autologin_is_on())

    def test_every_other_value_counts_as_off(self):
        # GDM's parser accepts only true/false/1/0; anything else falls back to
        # the key's default, which is off.
        for value in ("false", "False", "0", "yes", "on", "", "truee", "2"):
            with self.subTest(value=value):
                self.write_conf(conf(value))
                self.assertFalse(self.autologin_is_on())

    def test_an_empty_or_missing_autologin_user_is_off(self):
        self.write_conf(conf("True", user=""))
        self.assertFalse(self.autologin_is_on())
        self.write_conf("[daemon]\nAutomaticLoginEnable=True\n")
        self.assertFalse(self.autologin_is_on())

    def test_a_missing_file_is_off(self):
        self.assertFalse(self.autologin_is_on())

    def test_a_file_gkeyfile_refuses_is_off(self):
        # GDM falls back to its defaults when the load fails, so a valid
        # [daemon] block in an invalid file does not count.
        for bad in (ACCOUNTSSERVICE_CONF + "not a key file line\n",
                    "AutomaticLoginEnable=True\n" + ACCOUNTSSERVICE_CONF,
                    "[daemon\n" + ACCOUNTSSERVICE_CONF,
                    "[]\n" + ACCOUNTSSERVICE_CONF):
            with self.subTest(bad=bad):
                self.write_conf(bad)
                self.assertFalse(self.autologin_is_on())

    def test_the_key_only_counts_in_the_daemon_group(self):
        self.write_conf("[security]\nAutomaticLoginEnable=True\nAutomaticLogin=alice\n"
                        "[daemon]\n")
        self.assertFalse(self.autologin_is_on())

    def test_keys_are_case_sensitive(self):
        self.write_conf("[daemon]\nautomaticloginenable=True\nAutomaticLogin=alice\n")
        self.assertFalse(self.autologin_is_on())

    def test_a_later_duplicate_wins(self):
        self.write_conf(conf("False") + "[daemon]\nAutomaticLoginEnable=True\n")
        self.assertTrue(self.autologin_is_on())
        self.write_conf(conf("True") + "AutomaticLoginEnable=false\n")
        self.assertFalse(self.autologin_is_on())

    def test_comments_blanks_whitespace_and_crlf_are_read_as_gkeyfile_does(self):
        self.write_conf("# GDM configuration storage\r\n\r\n  [daemon]  \r\n"
                        "  # AutomaticLoginEnable=False\r\n"
                        "AutomaticLoginEnable  =  True\r\nAutomaticLogin = alice\r\n"
                        "[security]\r\n")
        self.assertTrue(self.autologin_is_on())

    def test_only_the_first_existing_config_is_read(self):
        second = os.path.join(self.tmp.name, "daemon.conf")
        with open(second, "w") as f:
            f.write(ACCOUNTSSERVICE_CONF)
        self.write_conf(conf("false"))
        enable = ("daemon", "AutomaticLoginEnable")
        self.assertEqual(fg.gdm_config((self.conf_path, second))[enable], "false")
        missing = os.path.join(self.tmp.name, "absent.conf")
        self.assertEqual(fg.gdm_config((missing, second))[enable], "True")


class TestTheSessionIsBroughtToTheFront(ForegroundCase):
    def test_an_online_autologin_session_is_activated(self):
        logind = FakeLogind(["online"])
        rc, log, _ = self.run_main(conf("true"), logind)
        self.assertEqual(rc, 0)
        self.assertEqual(logind.activations(), [["loginctl", "activate", "7"]])
        self.assertIn("is in front", log)

    def test_an_x11_autologin_session_is_activated_too(self):
        logind = FakeLogind(["online"], type="x11")
        self.run_main(conf("true"), logind)
        self.assertEqual(logind.activations(), [["loginctl", "activate", "7"]])

    def test_an_already_active_session_is_left_alone(self):
        logind = FakeLogind(["active"])
        rc, _, _ = self.run_main(conf("true"), logind)
        self.assertEqual(rc, 0)
        self.assertEqual(logind.activations(), [])

    def test_it_waits_for_a_session_that_appears_late(self):
        logind = FakeLogind([None, None, None, "online"])
        _, _, clock = self.run_main(conf("true"), logind)
        self.assertEqual(logind.activations(), [["loginctl", "activate", "7"]])
        self.assertEqual(clock.now, 3 * fg.POLL_INTERVAL + fg.POLL_INTERVAL)

    def test_a_session_that_never_appears_times_out_and_exits_zero(self):
        logind = FakeLogind([None])
        rc, log, clock = self.run_main(conf("true"), logind)
        self.assertEqual(rc, 0)
        self.assertEqual(logind.activations(), [])
        self.assertGreaterEqual(clock.now, fg.DEADLINE)
        self.assertLess(clock.now, fg.DEADLINE + 2 * fg.POLL_INTERVAL)
        self.assertIn("within 300s", log)

    def test_a_failed_activation_is_logged_retried_at_most_three_times_and_exits_zero(self):
        logind = FakeLogind(["online"], activate_rc=1)
        rc, log, _ = self.run_main(conf("true"), logind)
        self.assertEqual(rc, 0)
        self.assertEqual(len(logind.activations()), fg.MAX_ACTIVATIONS)
        self.assertEqual(fg.MAX_ACTIVATIONS, 3)
        self.assertIn("Access denied", log)
        self.assertIn("still in the background", log)

    def test_an_activation_the_greeter_overrides_is_retried_then_given_up(self):
        logind = FakeLogind(["online"], sticky=True)
        rc, log, _ = self.run_main(conf("true"), logind)
        self.assertEqual(rc, 0)
        self.assertEqual(len(logind.activations()), 3)
        self.assertIn("after 3 activation(s)", log)

    def test_logind_raising_is_logged_and_exits_zero(self):
        def broken(argv):
            raise OSError("loginctl: not found")
        rc, log, _ = self.run_main(conf("true"), broken)
        self.assertEqual(rc, 0)
        self.assertIn("loginctl: not found", log)


class TestNothingIsTouchedWithoutAutologin(ForegroundCase):
    def test_no_autologin_means_logind_is_never_asked(self):
        for text in (conf("false"), "[daemon]\n", None):
            with self.subTest(text=text):
                if text is None and os.path.exists(self.conf_path):
                    os.unlink(self.conf_path)
                logind = FakeLogind(["online"])
                rc, log, _ = self.run_main(text, logind)
                self.assertEqual(rc, 0)
                self.assertEqual(logind.calls, [])
                self.assertIn("not enabled", log)

    def test_another_users_session_is_never_activated(self):
        logind = FakeLogind(["online"], user="bob")
        self.run_main(conf("true", user="alice"), logind)
        self.assertEqual(logind.activations(), [])

    def test_a_session_that_is_not_a_seat0_graphical_user_session_is_ignored(self):
        for kw in ({"klass": "greeter"}, {"type": "tty"}, {"seat": ""},
                   {"seat": "seat1"}):
            with self.subTest(**kw):
                logind = FakeLogind(["online"], **kw)
                self.run_main(conf("true"), logind)
                self.assertEqual(logind.activations(), [])

    def test_a_closing_session_is_not_brought_back(self):
        logind = FakeLogind(["closing"])
        self.run_main(conf("true"), logind)
        self.assertEqual(logind.activations(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
