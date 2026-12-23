# DreamConnect — troubleshooting

## Agent shows offline on the portal, or the session freezes periodically

**Symptom:** after (re)starting the ScreenConnect client, the agent shows
**offline**; or, once connected, control freezes for ~20–30 s on a repeating
cycle.

**Cause:** an X display that accepts connections and never completes the
handshake. Every `gnome-shell` publishes a second X socket for
`GNOME_SETUP_DISPLAY` alongside the one it actually serves; Xwayland listens on
both, but only the first answers. ScreenConnect's own display detection
(`ClientService` → `getDisplayInfos`) probes every display it finds a cookie for
with `xdpyinfo`/`xrandr`/`xwininfo`/`xrdb`, has no per-probe timeout, and so
**hangs forever** on that socket — blocking the relay connection at startup and
freezing the session thread when detection re-runs.

**The display number is not fixed.** A shell serving `:0` publishes the dead
socket as `:1`; the GDM greeter serving `:1024` publishes `:1025`. Backstage mode
keeps the greeter running permanently, so its dead socket is present the whole
time — verified on Fedora 44 / GNOME 50.2, where `xdpyinfo :1024` answers and
`xdpyinfo :1025` never returns.

This is pre-existing GNOME/Xwayland behaviour, **not** the agent: the probe
hangs identically with the DreamConnect daemon stopped, and no Java is in that
shell probe path. ROADMAP item **B1** records this as answered: the hang is
ScreenConnect's (no per-probe timeout), the dead socket is GNOME's, and so the
wrapper below is permanent.

**Fix (applied by `install.sh`):** install the probe tools and a wrapper
(`host-fixes/xprobe-skip-broken-display.sh`) into `/usr/local/bin` — ahead of
`/usr/bin` in the service PATH — that bounds every probe with `timeout` and
remembers, for five minutes, any display that failed to answer. The wrapper keys
on behaviour, never on a display number: an earlier version hardcoded `:1` and
therefore missed the greeter's `:1025` entirely. Detection then completes in
milliseconds and never blocks.

**Emergency recovery** (if the client hangs offline before the wrapper is in
place):

```sh
sudo pkill -9 xrdb
```

The client's display probe then gets EOF and proceeds to connect within seconds.

## "Insert clipboard text" does nothing

Works as of **v1.2** (ROADMAP **F1**): the agent hooks the console-only native
path and routes the text to the daemon, which types it via Mutter — keymappable
characters directly, and anything else (non-US/Unicode) via a `wl-copy` + Ctrl+V
paste fallback. If it does nothing:

- Confirm **`wl-clipboard`** is installed (the paste fallback needs `wl-copy`).
- Check the client log for `clipboard keystrokes forwarded (<n> chars)` and the
  daemon log for `pasted <n> chars` / typed output.

## Dependencies (per distro)

`install.sh` installs these via the detected package manager. If your distro or a
package name isn't covered, install the equivalents by hand and re-run with
`DREAMCONNECT_SKIP_DEPS=1`:

| Need | Fedora (`dnf`) | Debian/Ubuntu (`apt`) | Arch (`pacman`) | openSUSE (`zypper`) |
|---|---|---|---|---|
| X11 probe tools | `xdpyinfo xrandr xwininfo` | `x11-utils x11-xserver-utils` | `xorg-xdpyinfo xorg-xrandr xorg-xwininfo` | `xdpyinfo xrandr xwininfo` |
| Python + GObject | `python3-gobject` | `python3-gi gir1.2-gstreamer-1.0` | `python-gobject` | `python3-gobject` |
| GStreamer PipeWire + base | `pipewire-gstreamer gstreamer1-plugins-base` | `gstreamer1.0-pipewire gstreamer1.0-plugins-base` | `gst-plugin-pipewire gst-plugins-base` | `gstreamer-plugins-pipewire gstreamer-plugins-base` |
| Clipboard paste fallback | `wl-clipboard` | `wl-clipboard` | `wl-clipboard` | `wl-clipboard` |
| JDK (to build the agent) | `java-latest-openjdk-devel` | `default-jdk` | `jdk-openjdk` | `java-21-openjdk-devel` |

Non-Fedora names are best-effort — corrections welcome. Only `dnf`/Fedora is
tested end to end today.

**`flock` (util-linux) is a hard prerequisite, not a best-effort one.** It is
what serialises the one-display-host-account-per-box decision against a second
concurrent run, so `install.sh` and `install.sh --uninstall` refuse to start at
all when it is missing rather than proceed unlocked. Every supported distro ships
it in the base system; if `flock --version` fails, install `util-linux`.

## "another dreamconnect install or uninstall is running"

`install.sh` holds a lock (`/etc/dreamconnect/install.lock`, beside
`install.state`) across the whole account decision — the guard read, the
`useradd`, and the state write — and `--uninstall` holds the same one across the
account removal. A second run refuses immediately rather than waiting: it has
created nothing, removed nothing, and left `install.state` untouched, so simply
re-run it once the first has finished. The kernel drops the lock when the holder
exits, including on a crash or a kill, so there is never a stale lock to clear by
hand.

## `--uninstall` kept `install.state` for an adopted display-host account

When `DREAMCONNECT_HOST_ACCOUNT` named an account that already existed, the
installer adopted it rather than creating it (`CREATED_ACCOUNT=0` in
`/etc/dreamconnect/install.state`). `--uninstall` never deletes an adopted
account, and it keeps `install.state`, because that file is the only record of
which account this box was configured for. The account may be served by LDAP or
SSSD, and a lookup through a degraded source cannot prove it is gone.

While the file names that account, an install under a *different* account is
refused, and running `--uninstall` again does not clear it. A second run is
safe: the first one restored the account's own AccountsService, dconf and
`environment.d` files, and a second one deletes a file only if it still holds
exactly what the installer wrote. One residual remains: an original file whose
bytes match the installer's own output cannot be told apart from it, so a
second run still deletes it. Once the adopted
account is no longer meant to be the display host, delete the file by hand:

```sh
sudo rm /etc/dreamconnect/install.state
```

## ScreenConnect takes up to 150 s to start after a reboot (backstage)

This is the start wait (#102), and it is intended. On a backstage install, the
ScreenConnect unit has a second drop-in, `dreamconnect-wait.conf`, beside
`dreamconnect.conf`. Its `ExecStartPre=` holds the client until four things
are true:

- the backstage session's frame exists;
- its daemon answers `PING`;
- the shell has published `dreamconnect-display.env`;
- root has registered the session.

Without the wait, ScreenConnect starts before all of these. Its JVM then comes
up with no display, and it shows nothing until somebody restarts it.

The wait gives up after 150 s. ScreenConnect then starts anyway, because a
broken bridge must not also cost you the remote way in. Its log line names
whatever was still missing:

```sh
journalctl -b -u 'connectwisecontrol-*' | grep dreamconnect-wait
```

`install.sh` restarts the client unit, so that restart can also take up to
150 s on a box whose daemon is not up yet. A classic (attended) install has no
wait, because its daemon only starts at login. Re-installing in classic mode
removes a wait left behind by an earlier backstage install.

The agent also retries a session it refused, every 2 s. So a daemon that
restarts later, or comes up after the wait gave up, is picked up without
restarting ScreenConnect. The client log then shows `recovered from an earlier
refusal`.

## The daemon crash-loops at startup with "cannot use the shared-memory frame"

This is #27's message, and since #102 it appears when the daemon **starts**.
Before #102 it appeared when the first client attached. The daemon now creates
its `/dev/shm` frame at startup, so the agent can see the session before
anyone connects. A frame owned by another account that cannot be reclaimed
therefore stops the daemon straight away, and `Restart=always` repeats it every
2 s.

The fix is unchanged: delete the frame the message names, as root, and the next
restart succeeds.

## Upgraded box still logs in automatically / `custom.conf.dreamconnect.bak` left behind

Only a box first installed **before** GDM autologin was removed from DreamConnect
(see the README) can show this. That installer set GDM to log the desktop user in
automatically at boot. Before its first edit it copied the GDM config to
`custom.conf.dreamconnect.bak`. Today's installer has no autologin code at all,
so `--uninstall` reverts neither change. This box therefore still boots straight
to an unlocked desktop. **That is the part worth fixing.** The leftover `.bak`
file is only clutter.

This cleanup is manual by decision (issue #22), not an `--uninstall` step. The
steps below follow from what the old installer wrote. They have not been run on a
real upgraded box.

1. Find the config. The old installer used the first of these two files that
   existed:

   ```sh
   ls -l /etc/gdm/custom.conf* /etc/gdm3/custom.conf* 2>/dev/null
   ```

   Fedora uses `/etc/gdm`; Debian and Ubuntu use `/etc/gdm3`. Name the one that
   holds `custom.conf.dreamconnect.bak`, because the later steps use it:

   ```sh
   conf=/etc/gdm/custom.conf    # or /etc/gdm3/custom.conf
   ```

2. In that file's `[daemon]` section, delete only the two lines the installer
   added: `AutomaticLoginEnable=true` and `AutomaticLogin=<user>`. Leave every
   other line alone.

3. Check the backup for autologin settings of its own:

   ```sh
   grep -n 'AutomaticLogin' "$conf.dreamconnect.bak"
   ```

   A plain, uncommented `AutomaticLogin*` line in its `[daemon]` section is a
   setting this box had *before* DreamConnect was installed. If you want it
   back, copy that line back into `[daemon]`. Lines that start with `#` are
   GDM's stock comments, and putting them back is optional.

4. Delete the backup:

   ```sh
   sudo rm "$conf.dreamconnect.bak"
   ```

**Do not restore the `.bak` over `custom.conf` wholesale.** The backup is a copy
of the config from the day of the *first* install. Copying it back would also undo
every change made to the live config since then for other reasons.

The change takes effect at the next GDM start, which is the next reboot.

## Checking status

```sh
# daemon (runs as the desktop user)
sudo -u <user> XDG_RUNTIME_DIR=/run/user/<uid> systemctl --user status dreamconnect-daemon

# is the agent loaded in the client JVM?
sudo grep -a dreamconnect-agent /var/log/connectwisecontrol-*

# is the daemon capturing + reachable?  (run as the desktop user)
python3 /opt/dreamconnect/runtime/test_client.py     # if the source is present
```

A healthy attach logs, in the ScreenConnect client log:

```
[dreamconnect-agent] installed; Robot peer will be swapped on next Robot()
[dreamconnect-agent] attached to daemon; geometry 1920 1080; replacing X11 Robot peer
```
