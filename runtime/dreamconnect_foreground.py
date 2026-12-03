#!/usr/bin/env python3
"""Bring GDM's autologin session to the front, once, at boot (#104).

On a backstage host whose GDM is configured for autologin, the autologin
session can come up `online` -- running, but behind the idle greeter -- and
ScreenConnect's picker then never offers it. The owner's decision was to make
the session the foreground one rather than teach the picker to offer a
background session, so this reads GDM's own configuration, waits for that
user's session to appear on seat0, and runs `loginctl activate` on it.

It never writes GDM's configuration and never decides that autologin should
be on: it acts only when GDM's own config already says so, however that was
configured (GNOME Settings, by hand, or anything else).

Every failure is logged and the exit status is always 0. Nothing depends on
this unit, and an autologin session left in the background is the state the
box was in before it existed -- not a reason to fail a boot.

Root only: activating another user's session needs it.
"""
import os
import subprocess
import sys
import time
from collections import namedtuple

# The first that exists is GDM's. Fedora's GDM is built with /etc/gdm; Debian's
# gdm3 package with /etc/gdm3 and the daemon.conf name. Only Fedora is verified.
GDM_CONFIGS = ("/etc/gdm/custom.conf", "/etc/gdm3/custom.conf",
               "/etc/gdm3/daemon.conf")

POLL_INTERVAL = 2
DEADLINE = 300
MAX_ACTIVATIONS = 3

# Duplicates dreamconnect_sessiond's parse_sessions rather than importing it:
# the installer deploys neither sessiond nor discovery, so an import that works
# from a checkout would fail on every installed box.
SESSION_PROPERTIES = ("Id", "Name", "Class", "Type", "State", "Seat")
Session = namedtuple("Session", "id user klass type state seat")


def log(*a):
    print("[dreamconnect-foreground]", *a, file=sys.stderr, flush=True)


def parse_keyfile(text):
    """GKeyFile text -> {(group, key): value}, or None if GLib would refuse it.

    GDM loads custom.conf with g_key_file_load_from_file, so this follows
    GKeyFile rather than configparser: a line is stripped of leading whitespace;
    `#` starts a comment; `[name]` opens a group (a group seen twice is the same
    group); a key is everything before the first `=` with trailing whitespace
    cut, its value everything after with leading whitespace cut; keys are
    case-sensitive and a later duplicate replaces an earlier one. Any other line,
    or a key before the first group, fails the whole load -- and GDM then runs
    on its built-in defaults, in which autologin is off.

    configparser was ruled out because it lowercases keys, accepts `:` as a
    separator and continuation lines, and refuses duplicates: every one of
    those is a file GDM reads differently from it.
    """
    values, group = {}, None
    for raw in text.split("\n"):
        line = raw.rstrip("\r").lstrip(" \t\f\v")
        if not line or line.startswith("#"):
            continue
        if line.startswith("["):
            # GLib accepts blanks after the `]`, and no empty or bracketed name.
            header = line.rstrip(" \t")
            name = header[1:-1]
            if not header.endswith("]") or not name or "[" in name or "]" in name:
                return None
            group = name
            continue
        key, sep, value = line.partition("=")
        key = key.rstrip(" \t\f\v")
        if not sep or not key or group is None:
            return None
        values[(group, key)] = value.lstrip(" \t\f\v")
    return values


def gdm_boolean(value):
    """GDM's gdm_settings_parse_value_as_boolean: `true` in any ASCII case, or `1`.

    Case-insensitive is the point (#104): accountsservice -- which is what GNOME
    Settings > Users drives -- writes `AutomaticLoginEnable=True`, and the run
    before this one compared case-sensitively and read that as off. Anything
    else GDM fails to parse falls back to the key's default, which is false, so
    `yes`/`on` are off here exactly as they are to GDM.
    """
    return value is not None and (value.lower() == "true" or value == "1")


def gdm_config(paths=GDM_CONFIGS):
    """GDM's settings as {(group, key): value}; empty if GDM runs on its defaults.

    Only the first config that exists is read: that is the file GDM loads. A
    file that cannot be read or parsed means GDM's built-in defaults, in which
    autologin is off, so it reads as empty rather than as an error.
    """
    for path in paths:
        if not os.path.exists(path):
            continue
        try:
            with open(path, encoding="utf-8", errors="replace") as f:
                values = parse_keyfile(f.read())
        except OSError as e:
            log(f"could not read {path}: {e}")
            return {}
        if values is None:
            log(f"{path} is not a valid key file, so GDM runs on its defaults: autologin off")
            return {}
        return values
    return {}


def parse_sessions(text):
    """`loginctl show-session` property blocks -> [Session]."""
    sessions, current = [], {}

    def flush():
        if current.get("Id"):
            sessions.append(Session(current["Id"], current.get("Name", ""),
                                    current.get("Class", ""),
                                    current.get("Type", ""),
                                    current.get("State", ""),
                                    current.get("Seat", "")))
        current.clear()

    for line in text.splitlines():
        line = line.strip()
        if not line:
            flush()
            continue
        key, _, value = line.partition("=")
        if key in SESSION_PROPERTIES:
            current[key] = value
    flush()
    return sessions


def autologin_session(sessions, user):
    """That user's graphical session on seat0, or None.

    Class `user` and a graphical type keep out the user's own ssh or
    linger-manager sessions, which also carry their name but cannot be put in
    front of anything. `closing` is left out: activating a session that is
    ending would bring a dying desktop to the front.
    """
    for s in sessions:
        if (s.user == user and s.klass == "user" and s.type in ("wayland", "x11")
                and s.state in ("online", "active") and s.seat == "seat0"):
            return s
    return None


def _run_command(argv):
    return subprocess.run(argv, capture_output=True, text=True, timeout=20)


def list_sessions(run):
    listing = run(["loginctl", "list-sessions", "--no-legend"])
    if listing.returncode != 0:
        log(f"loginctl list-sessions failed: {listing.stderr.strip()}")
        return []
    ids = [line.split()[0] for line in listing.stdout.splitlines() if line.split()]
    if not ids:
        return []
    out = run(["loginctl", "show-session", *ids,
               *("-p" + p for p in SESSION_PROPERTIES)])
    return parse_sessions(out.stdout)


def bring_to_front(user, run, sleep, clock, deadline=DEADLINE,
                   interval=POLL_INTERVAL, max_activations=MAX_ACTIVATIONS):
    """Wait for `user`'s session and make it the active one. True once it is.

    Success is read back from logind rather than taken from activate's exit
    status: GDM can put the greeter back in front after an activate that
    succeeded, and only the session's own State says which of the two won.
    """
    end = clock() + deadline
    tries = 0
    while True:
        session = autologin_session(list_sessions(run), user)
        if session and session.state == "active":
            log(f"session {session.id} of {user} is in front")
            return True
        if session:
            if tries >= max_activations:
                log(f"session {session.id} of {user} is still in the background "
                    f"after {tries} activation(s); leaving it there")
                return False
            tries += 1
            result = run(["loginctl", "activate", session.id])
            if result.returncode != 0:
                log(f"loginctl activate {session.id} failed "
                    f"(exit {result.returncode}): {result.stderr.strip()}")
        if clock() >= end:
            log(f"no autologin session of {user} came to the front within {deadline}s")
            return False
        sleep(interval)


def activate(run=None, sleep=time.sleep, clock=time.monotonic):
    """The unit's entry: activate GDM's autologin session if GDM has one. Always 0.

    The autologin decision is made here, off GDM's own two keys, so that what
    counts as "on" is visible where the action is taken: AutomaticLoginEnable
    read as GDM reads a boolean, and a non-empty AutomaticLogin. Either missing
    and logind is never asked anything.
    """
    # DC_GDM_CONFIG names the one config to read, so tests never touch /etc.
    paths = (os.environ["DC_GDM_CONFIG"],) if os.environ.get("DC_GDM_CONFIG") else GDM_CONFIGS
    try:
        values = gdm_config(paths)
        enable = values.get(("daemon", "AutomaticLoginEnable"))
        user = values.get(("daemon", "AutomaticLogin"), "")
        if not gdm_boolean(enable) or not user:
            log("GDM autologin is not enabled; nothing to bring to the front")
            return 0
        bring_to_front(user, run or _run_command, sleep, clock)
    except Exception as e:  # noqa: BLE001 -- a boot helper must never fail the boot
        log(f"giving up: {e!r}")
    return 0


if __name__ == "__main__":
    sys.exit(activate())
