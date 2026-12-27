#!/usr/bin/env bash
#
# dreamconnect installer. Wires up the two halves of the bridge:
#   * a user systemd service running the runtime daemon (Wayland capture/input);
#   * a systemd drop-in on the ScreenConnect client unit that injects the agent
#     via JAVA_TOOL_OPTIONS.
#
# Run as root (it writes /opt and /etc/systemd/system):   sudo ./install.sh
# Uninstall:                                              sudo ./install.sh --uninstall
#
# Overrides via environment:
#   DREAMCONNECT_USER=<name>   desktop user (default: auto-detected graphical session)
#   MONITOR=<connector>        capture source (default: auto-detected / HDMI-2)
#   INSTALL_DIR=<path>         default /opt/dreamconnect
#   DREAMCONNECT_SKIP_DEPS=1   don't touch the package manager (deps preinstalled)
#   DREAMCONNECT_HOST_ACCOUNT_SUDO=1
#                              give the display-host account passwordless sudo,
#                              so an operator can administer the box from the
#                              backstage desktop. NOPASSWD is not a choice: the
#                              account has no password. Opt-in and reversible;
#                              only meaningful with DREAMCONNECT_HOST_ACCOUNT.
#   DREAMCONNECT_FPS=<n>        session fps ceiling (backstage default 60; 0 = SC's
#                              stock 20). Lifts SC's fixed 50ms frame interval. The agent
#                              always logs the achieved fps either way.
#   DREAMCONNECT_BACKSTAGE=1   backstage mode: run the bridge against a headless
#                              `gnome-shell --headless` started by the lingering
#                              user manager, capturing a Mutter virtual monitor.
#                              Needs no monitor, no HDMI dummy plug, no login and
#                              no autologin — the box is reachable from boot with
#                              the greeter still up. The operator gets a private
#                              admin desktop, NOT the console user's session.
#   DREAMCONNECT_BACKSTAGE_RES=<WxH>
#                              backstage screen size (default 1280x720). This is
#                              the real resolution: a virtual monitor has no
#                              intrinsic size, so whatever is asked for is what
#                              the operator sees.
#   DREAMCONNECT_HOST_ACCOUNT=<name>
#                              run the bridge in a dedicated display-host account
#                              instead of the human's session: creates the account
#                              if absent, hides it from the greeter, disables
#                              idle/lock for it, and runs the bridge there. The
#                              account never logs in, so this implies (and turns
#                              on) DREAMCONNECT_BACKSTAGE=1. Opt-in; unset means
#                              the detected desktop user. One host account per
#                              box: once one is installed, a re-run naming a
#                              DIFFERENT account is refused — run --uninstall
#                              first to switch.
#
# Dependencies are installed via the detected package manager (apt/dnf/zypper/
# pacman); see docs/troubleshooting.md for the per-distro package list if your
# distro isn't covered or a name differs.
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/opt/dreamconnect}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ACTION="${1:-install}"

# Function definitions live in the library so they can be unit-tested without
# root; everything below is the install sequence itself.
source "$HERE/install-lib.sh"

[ "$(id -u)" -eq 0 ] || die "run as root (sudo $0)"

# The human's own graphical session — always detected, even when a display-host
# account also exists. It's the fallback identity when DREAMCONNECT_HOST_ACCOUNT
# is unset (today's behaviour, unchanged below), and it's the account
# host_account_removable refuses to ever delete.
#
# Tolerated empty rather than fatal: a display-host box is managed over SC's root
# channel or SSH with nobody logged in locally, so "no graphical session at all"
# is a normal state for it. The paths that genuinely need a session still refuse
# without one — see uninstall()'s classic-mode branch.
PROTECTED_USER="$(detect_user 2>/dev/null)" || PROTECTED_USER=""

# --- find the ScreenConnect unit --------------------------------------------
# `|| true` because systemctl exits non-zero when its pattern matches nothing,
# and under `set -o pipefail` that would abort the whole script on a box with no
# ScreenConnect client installed — including an --uninstall that still has an
# account to clean up. The empty case is handled everywhere SC_UNIT is used.
SC_UNIT="$(systemctl list-unit-files --no-legend 'connectwisecontrol-*.service' 2>/dev/null \
           | awk '{print $1}' | head -1 || true)"

uninstall() {
  echo ">> uninstalling"
  # The same lock the install path takes, and the first thing this function does
  # (#32). This is that race from the other side, and its window is the wider of
  # the two: the read below and the state delete at the end of this function are
  # ~150 lines apart, with the whole account removal in between. Locking only the
  # install path would leave the race reachable from here — a concurrent install
  # could record an account while this run is deleting the record of another.
  #
  # Before read_install_state on purpose: a run refused here has read nothing,
  # removed nothing and deleted nothing, so the state-preserved branch at the
  # bottom (#30) is reached exactly as before — the lock can never be the reason
  # install.state disappears.
  acquire_install_lock "uninstall" \
    || die "another dreamconnect install or uninstall is running; wait for it to finish and re-run (nothing was removed)"
  # The other place install.state is legitimately mutated, so the other place a
  # temp file orphaned by an interrupted write can be cleared (#34). Under the
  # lock, and unconditional rather than gated on HOST_ACCOUNT: a stray sibling
  # can predate this run's mode, and the uninstall below only ever `rm -f`s the
  # literal install.state path.
  sweep_stale_install_state_tmp
  # Safe defaults when there is no state file — i.e. DREAMCONNECT_HOST_ACCOUNT
  # was never used, and everything below reverts the desktop user's install.
  read_install_state

  local target_name target_uid target_home
  if [ -n "$HOST_ACCOUNT" ]; then
    target_name="$HOST_ACCOUNT"
    target_uid="$HOST_UID"
    # `|| true` on the pipeline: passwd_entry now exits non-zero for an account
    # that is absent (1), one it could not look up (2), and one absent from
    # `files` while another passwd source went unproven (3, #65), and under
    # `set -o pipefail` an unguarded assignment would abort --uninstall on
    # exactly the hand-deleted account it exists to clean up after. An empty
    # home is what every path below already expects when there is no entry, and
    # the decision that genuinely needs the two apart is
    # uninstall_host_account's, which makes it for itself.
    target_home="$(passwd_entry "$target_name" | cut -d: -f6 || true)"
  else
    # Classic mode has no state file, so the detected session is the only thing
    # that says whose install to revert — here it really is required.
    [ -n "$PROTECTED_USER" ] || die "could not detect a graphical session user; set DREAMCONNECT_USER= (or use DREAMCONNECT_HOST_ACCOUNT for unattended installs)"
    target_name="$PROTECTED_USER"
    target_uid="$(id -u "$target_name")"
    # Through passwd_entry, not a second copy of the getent pattern, so the one
    # place that classifies a failed lookup is the only place that does it. Not
    # `|| true` like the branch above: this name came from a live session, so
    # neither absence nor a failed lookup is a state to carry on from — and
    # under pipefail today it aborted here anyway, silently.
    target_home="$(passwd_entry "$target_name" | cut -d: -f6)" \
      || die "could not look up $target_name in the passwd source"
  fi
  local target_run_user=(sudo -u "$target_name" env "XDG_RUNTIME_DIR=/run/user/$target_uid" \
                          "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$target_uid/bus")

  "${target_run_user[@]}" systemctl --user disable --now dreamconnect-daemon.service 2>/dev/null || true
  # Backstage installs only: stopping the shell unit tears down the headless
  # session itself. Unconditional and quiet, exactly like the daemon line above —
  # a classic install simply has no such unit.
  "${target_run_user[@]}" systemctl --user disable --now dreamconnect-backstage.service 2>/dev/null || true
  # The session-switch CLI and its active-session pointer. On-demand user sessions
  # are transient systemd-run units that die with the user manager; the pointer
  # and the PATH symlink are ours to remove.
  rm -f /usr/local/bin/dreamconnect-session
  rm -rf /run/dreamconnect
  # Drop the shm frame with the daemon that owned it. Leaving it behind is not
  # just an 8 MB leak: /dev/shm is sticky, so a later install under a different
  # account cannot unlink it and every write fails with EACCES (#27). Both the
  # uid-scoped path and the legacy unscoped one.
  rm -f "/dev/shm/dreamconnect.frame.$target_uid" /dev/shm/dreamconnect.frame
  # $target_home is passwd field 6 verbatim, and an account deleted by hand
  # before --uninstall leaves it empty — which points this rm at root's own
  # /.config/systemd/user. `rm -f` is silent about that today, but silence is an
  # accident, not a guard. Skipped rather than fatal, for the same reason
  # remove_no_idle_lock's failure is non-fatal below: everything after this line
  # (the SC drop-in, the dconf revert, the account, the state file) is exactly
  # what a box whose account is already gone still needs reverted.
  if valid_home_dir "$target_home"; then
    # The enablement symlink first, then the unit file it points at. The
    # `systemctl --user disable --now` above is what would normally remove it,
    # but on a host account whose user manager is not up that call fails and
    # its `|| true` swallows the failure -- leaving a dangling symlink that
    # makes every later daemon-reload complain forever (#28).
    #
    # Both target names, because which one `enable` populated depends on the
    # install mode ($SESSION_UNIT: graphical-session.target for an attended
    # install, the backstage unit otherwise) and uninstall is not told which
    # mode this box was installed in.
    rm -f "$target_home/.config/systemd/user/graphical-session.target.wants/dreamconnect-daemon.service" \
          "$target_home/.config/systemd/user/dreamconnect-backstage.service.wants/dreamconnect-daemon.service"
    rm -f "$target_home/.config/systemd/user/dreamconnect-daemon.service" \
          "$target_home/.config/systemd/user/dreamconnect-backstage.service"
  else
    echo "!! skipping the daemon unit removal for $target_name: unusable home directory '$target_home' — continuing"
  fi
  "${target_run_user[@]}" systemctl --user daemon-reload 2>/dev/null || true
  # Here, with the other calls into the account's live user manager, and not down
  # in the HOST_ACCOUNT block below: the `loginctl disable-linger` further down is
  # the only thing stopping user@<uid>.service on a reused account (CREATED_ACCOUNT=0,
  # so uninstall_host_account's terminate-user never runs), and systemd takes
  # /run/user/<uid> down with it — after that there is no manager left to unset
  # DCONF_PROFILE in. Still the reverse of the install order: clear DCONF_PROFILE
  # from the live manager first, then remove_no_idle_lock deletes the profile it
  # names, so the manager never spends the uninstall pointing at an absent profile
  # (dconf's null configuration).
  #
  # Never fatal, for the same reason as its neighbours below: a refusal here (a
  # reserved name in a tampered state file, or a manager that is simply not
  # running) must not stop the account deletion, which is the whole point.
  if [ -n "$HOST_ACCOUNT" ]; then
    unpush_dconf_environment "$HOST_ACCOUNT" "$target_uid" 2>/dev/null \
      || echo "!! could not clear DCONF_PROFILE from $HOST_ACCOUNT's user manager — continuing"
  fi
  if [ -n "$SC_UNIT" ]; then
    rm -f "/etc/systemd/system/$SC_UNIT.d/dreamconnect.conf" \
          "/etc/systemd/system/$SC_UNIT.d/dreamconnect-wait.conf"
    rmdir "/etc/systemd/system/$SC_UNIT.d" 2>/dev/null || true
    systemctl daemon-reload
    systemctl restart "$SC_UNIT" || true
  fi
  for t in xdpyinfo xrandr xwininfo xrdb xdotool; do
    [ -L "/usr/local/bin/$t" ] && rm -f "/usr/local/bin/$t"
  done
  rm -f /usr/local/bin/.dc-xprobe-wrapper
  # The register instance and its unit. $INSTALL_DIR is deliberately left in
  # place by this uninstall, so an enabled instance would keep finding its
  # ExecStart and keep failing on every boot. Stopping it also removes that
  # account's registry entry, via the unit's own ExecStop.
  if [ -n "$target_uid" ]; then
    systemctl disable --now "dreamconnect-register@$target_uid.service" 2>/dev/null || true
  fi
  rm -f /etc/systemd/system/dreamconnect-register@.service
  # The supervisor first, so it cannot re-attach a session while we are removing
  # the units it drives. Stopping it deliberately leaves existing entries alone
  # — they describe sessions that are still live — and the attach instances go
  # with their own units below.
  systemctl disable --now dreamconnect-sessiond.service 2>/dev/null || true
  for unit in $(systemctl list-units --all --no-legend 'dreamconnect-attach@*' 2>/dev/null | awk '{print $1}'); do
    systemctl stop "$unit" 2>/dev/null || true
  done
  rm -f /etc/systemd/system/dreamconnect-sessiond.service \
        /etc/systemd/system/dreamconnect-attach@.service
  # Disabled as well as removed: a dangling enablement symlink in
  # graphical.target.wants would make every later daemon-reload complain.
  systemctl disable --now dreamconnect-foreground.service 2>/dev/null || true
  rm -f /etc/systemd/system/dreamconnect-foreground.service
  systemctl daemon-reload 2>/dev/null || true
  # Undo the linger install always enables — previously never reverted here,
  # a pre-existing gap (see ROADMAP.md H6).
  loginctl disable-linger "$target_name" 2>/dev/null || true

  if [ -n "$HOST_ACCOUNT" ]; then
    # Never fatal: a refusal here (a reserved name in a tampered state file)
    # must not stop the account deletion below, which is the whole point.
    # DCONF_PROFILE was already cleared from the live manager above, so this
    # deletes a profile nothing is pointing at any more. CREATED_ACCOUNT lets an
    # account we created drop an older release's keyfile as well (#107).
    remove_no_idle_lock "$HOST_ACCOUNT" "$target_home" "$CREATED_ACCOUNT" \
      || echo "!! could not fully revert idle-lock config for $HOST_ACCOUNT — continuing"
    # Unconditional: install.state does not record whether sudo was granted, and
    # leaving a passwordless root rule behind for a deleted account is the worst
    # thing this uninstall could do.
    revoke_host_account_sudo "$HOST_ACCOUNT" \
      || echo "!! could not remove the sudo rule for $HOST_ACCOUNT — check /etc/sudoers.d/dreamconnect-$HOST_ACCOUNT by hand"
    # ensure_host_account backs up a pre-existing marker before overwriting it
    # (a pre-existing account may not be ours), or writes one fresh if there
    # wasn't one — this restores the original in the first case, and removes
    # what we created in the second, so a pre-existing account isn't left
    # hidden from GDM after we're uninstalled.
    # Not fatal either, and for the same reason as the line above: under set -e a
    # refusal would abort the uninstall before the account deletion below.
    remove_accountsservice_marker "$HOST_ACCOUNT" \
      || echo "!! could not revert the AccountsService marker for $HOST_ACCOUNT — continuing"
    # Set only by a removal that succeeded. It used to default to 1, so an adopted
    # account (CREATED_ACCOUNT=0), which this branch never removes, had its
    # install.state deleted anyway while the account itself stayed live (#65).
    # The owner ruled that the record outlives an adopted account: it is the only
    # thing naming the account this box was configured for.
    local account_removed=0
    if [ "$CREATED_ACCOUNT" = "1" ]; then
      # If the host account ever does hold the active session, detect_user
      # returns it and rail 3 would refuse to remove the very account this
      # feature exists to remove. Protecting an account from itself is
      # meaningless; the other five rails (uid≠0, safe home, not $SUDO_USER,
      # state agreement, exact GECOS marker) still prove it's ours.
      local protect_arg="$PROTECTED_USER"
      [ "$protect_arg" != "$HOST_ACCOUNT" ] || protect_arg=""
      if uninstall_host_account "$HOST_ACCOUNT" "$protect_arg" "$target_uid"; then
        echo ">> removed display-host account $HOST_ACCOUNT"
        account_removed=1
      else
        echo "!! could not remove display-host account $HOST_ACCOUNT — left in place, check manually"
      fi
    else
      echo ">> display-host account $HOST_ACCOUNT was adopted, not created, by the installer — left in place"
    fi
    # The state file is the only thing that says this account is ours: rails 5/6
    # read it. Deleting it after a failed removal (userdel exits 8 while the
    # session is still winding down, say) would leave the account permanently
    # unremovable by this tool, so keep it and let a re-run retry.
    if [ "$account_removed" = "1" ]; then
      rm -f "$(install_state_file)"
    elif [ "$CREATED_ACCOUNT" = "1" ]; then
      echo "!! state preserved at $(install_state_file) so a future --uninstall can retry account removal"
    else
      # A later install under a DIFFERENT account is refused while this file
      # names $HOST_ACCOUNT, and "run --uninstall first" cannot clear it: only
      # the operator knows when an adopted account is no longer wanted.
      echo "!! state preserved at $(install_state_file): it records $HOST_ACCOUNT, which is still live; delete that file by hand once $HOST_ACCOUNT is no longer meant to be the display host"
    fi
  fi
  # End of the critical section: both exits from the branch above have settled
  # install.state — deleted, or deliberately kept for a retry — so there is
  # nothing left for a concurrent run to interleave with. Explicit rather than
  # left to the `exit 0` below, so the release stays visible next to what it
  # guards if this function ever grows a second exit.
  release_install_lock

  echo ">> removed service wiring + probe wrappers (left $INSTALL_DIR in place)"
  exit 0
}
[ "$ACTION" = "--uninstall" ] && uninstall

# --- detect the capture monitor ---------------------------------------------
# Always probed through the human's own active session: the probe is a D-Bus
# call into Mutter, and the display-host account resolved below has no session
# of its own at install time, so probing as it would silently fall back to the
# hardcoded default. RUN_USER is reassigned to the resolved identity right after.
#
# Empty when there is no session to probe through at all — bootstrapping a
# display-host account on a headless box over SSH. `id -u ""` would fail and
# set -e would abort the install right here, so build the prefix only when there
# is a user for it; detect_monitor's own fallback then yields the default.
if [ -n "$PROTECTED_USER" ]; then
  RUN_USER=(sudo -u "$PROTECTED_USER" env "XDG_RUNTIME_DIR=/run/user/$(id -u "$PROTECTED_USER")" \
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u "$PROTECTED_USER")/bus")
else
  RUN_USER=()
fi
# --- backstage mode ---------------------------------------------------------
# Backstage runs the bridge against `gnome-shell --headless` under the lingering
# user manager: no monitor, no dummy plug, no login, no autologin. Resolved here,
# before anything is created, because it changes which unit the daemon hangs off
# and removes the GDM requirement below.
BACKSTAGE=0
BACKSTAGE_RES=""
# A named Wayland display keeps the backstage shell distinct from any real
# session the human may later log into on the same box.
BACKSTAGE_WAYLAND_DISPLAY="dreamconnect"
if [ "${DREAMCONNECT_BACKSTAGE:-}" = "1" ]; then
  BACKSTAGE=1
  BACKSTAGE_RES="$(backstage_resolution "${DREAMCONNECT_BACKSTAGE_RES:-}")" \
    || die "fix DREAMCONNECT_BACKSTAGE_RES and re-run"
  backstage_supported \
    || die "DREAMCONNECT_BACKSTAGE=1 but gnome-shell is not installed; backstage runs 'gnome-shell --headless' and cannot work without it"
  # The backstage shell runs in the HOME of whatever account it is installed
  # under, so pointing it at a human's account hands every operator that
  # person's files — and their app state, which is visible the moment the
  # desktop restores a session. A dedicated account is the isolated form.
  if [ -z "${DREAMCONNECT_HOST_ACCOUNT:-}" ]; then
    echo "!! WARNING: backstage without DREAMCONNECT_HOST_ACCOUNT runs the headless desktop"
    echo "   in a human user's HOME — operators get that user's files and app state."
    echo "   For anything but a test box, isolate it:"
    echo "     DREAMCONNECT_BACKSTAGE=1 DREAMCONNECT_HOST_ACCOUNT=screenconnect ./install.sh"
  fi
fi

# A backstage session has no connector to name — Mutter conjures the monitor —
# and probing for one on a box with no session would just log a fallback.
if [ "$BACKSTAGE" -eq 1 ]; then
  MONITOR=""
else
  MONITOR="$(detect_monitor)"
fi

# --- resolve the identity the daemon and socket will run under --------------
# "user" and "local" are dconf's own default profile and its shared system db;
# configure_no_idle_lock refuses them, and it only runs long after the account
# exists. "root" is not a dconf name at all — it is simply the account every
# other rail here exists to protect; host_account_installable refuses it too,
# but only through the generic "already installed" die below, which is a lie on
# a fresh box. Refuse all three here instead, before anything at all is created,
# so a reserved name can never leave an account behind that the later failure
# never recorded.
case "${DREAMCONNECT_HOST_ACCOUNT:-}" in
  root|user|local)
    die "DREAMCONNECT_HOST_ACCOUNT=$DREAMCONNECT_HOST_ACCOUNT is a reserved name (root/user/local); choose a different account name" ;;
esac
# And the shape of the name itself, at the entry point, before ensure_host_account
# or resolve_host_identity ever sees it: `getent passwd 1000` resolves by UID, so
# an all-numeric name would silently bind the whole install to whoever owns that
# uid, and a name carrying "/" or "." walks past the string comparison above.
if [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ] && ! valid_account_name "$DREAMCONNECT_HOST_ACCOUNT"; then
  die "DREAMCONNECT_HOST_ACCOUNT=$DREAMCONNECT_HOST_ACCOUNT is not a valid account name (must start with a letter or underscore, contain only letters/digits/underscore/hyphen, and be at most 32 characters)"
fi
# --- serialise the whole account decision -----------------------------------
# From here down to write_install_state is ONE critical section, held against any
# other install.sh or --uninstall on this box (#32). Everything inside it is a
# step in deciding, and then recording, which display-host account this box has:
# the guard reads install.state, ensure_host_account runs useradd, and
# write_install_state takes the single slot.
#
# The span deliberately covers the useradd. A lock around only the state read and
# the state write would serialise the slot and still let both runs create an
# account — the last writer records its own, and the loser's account is left on
# the box with nothing naming it, which is the same unrecoverable shape as a
# deleted install.state (#30): no later --uninstall can find it to remove it.
# Narrowing this for tidiness re-opens the very race it closes.
#
# `|| die` and no waiting: a concurrent install is an operator mistake, not a
# queue, and the refusal has to come before anything is created. acquire_install_lock
# names the conflict itself; this adds the abort.
acquire_install_lock "install" \
  || die "another dreamconnect install or uninstall is running; wait for it to finish and re-run (nothing was changed)"
# One display-host account per box: a re-run naming a different account than
# install.state records is refused (its predecessor's dconf profile, linger and
# AccountsService marker would become unreachable by --uninstall), and a re-run
# naming none at all continues under the recorded one. Asked here, before
# ensure_host_account can create anything and long before write_install_state
# overwrites the single slot — and the answer is what the rest of the run uses.
DREAMCONNECT_HOST_ACCOUNT="$(host_account_installable "${DREAMCONNECT_HOST_ACCOUNT:-}")" \
  || die "this box already has a display-host account installed; run $0 --uninstall first
   (if install.state itself records an invalid or reserved account name, --uninstall
   will refuse it too; delete $(install_state_file) by hand to recover)"
# A display-host account never logs in, and autologin — the thing that used to
# log it in — is gone. Backstage is now the only way it can run a session at all,
# so the account implies it rather than requiring the operator to ask for both.
# Resolved here, after host_account_installable, so a bare re-run on a box that
# already records an account still gets backstage.
if [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ] && [ "$BACKSTAGE" -eq 0 ]; then
  echo ">> DREAMCONNECT_HOST_ACCOUNT implies backstage — the account never logs in"
  BACKSTAGE=1
  BACKSTAGE_RES="$(backstage_resolution "${DREAMCONNECT_BACKSTAGE_RES:-}")" \
    || die "fix DREAMCONNECT_BACKSTAGE_RES and re-run"
  backstage_supported \
    || die "a display-host account needs backstage, which runs 'gnome-shell --headless', but gnome-shell is not installed"
  MONITOR=""
fi
if [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ]; then
  ensure_host_account "$DREAMCONNECT_HOST_ACCOUNT"
  HOST_WAS_CREATED="$ACCOUNT_WAS_CREATED"
fi
IDENTITY="$(resolve_host_identity "${DREAMCONNECT_HOST_ACCOUNT:-}" "$PROTECTED_USER")" \
  || die "could not resolve the identity to install the daemon under"
read -r USER_NAME USER_UID USER_HOME _ <<<"$IDENTITY"
# resolve_host_identity copies passwd field 6 out verbatim, and every later use
# of $USER_HOME is a root write pasted into it: the `install -d`, the daemon unit
# and its chown, and configure_no_idle_lock's two home files. An empty or
# malformed field aims all of them at root's own /.config. Refused here, before
# the first of them runs: this is the install side, with an operator present, and
# files laid down under a bad home are artefacts --uninstall can never find again.
valid_home_dir "$USER_HOME" \
  || die "the account $USER_NAME has an unusable home directory ('$USER_HOME'); fix its passwd entry and re-run"
RUN_USER=(sudo -u "$USER_NAME" env "XDG_RUNTIME_DIR=/run/user/$USER_UID" \
          "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$USER_UID/bus")

# The account now exists, so record it before anything else can fail: every
# later step (deps, build, deploy, linger, the daemon unit) is a chance to abort,
# and --uninstall can only revert what this file names.
if [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ]; then
  write_install_state "$USER_NAME" "$USER_UID" "$HOST_WAS_CREATED"
fi
# End of the critical section opened above: the slot is read, the account exists
# and the record names it, so a second run can now take its turn and be refused
# by host_account_installable rather than by the lock. Everything below (deps,
# build, deploy, units) touches no account and no state file, and holding the
# lock across the package manager would make a slow install look like a hung one.
release_install_lock

echo ">> desktop user : $USER_NAME (uid $USER_UID)"
echo ">> SC unit      : ${SC_UNIT:-<none found>}"
if [ "$BACKSTAGE" -eq 1 ]; then
  echo ">> capture      : backstage virtual monitor $BACKSTAGE_RES (no physical connector)"
else
  echo ">> capture mon  : $MONITOR"
fi
echo ">> install dir  : $INSTALL_DIR"

# --- dependencies (distro-agnostic, best-effort) ----------------------------
# The agent + daemon are distro-neutral, but they need: the X11 probe tools SC
# uses for geometry (xdpyinfo/xrandr/xwininfo), python3 + GObject introspection,
# the GStreamer PipeWire source + base plugins (pipewiresrc/videoconvert/appsink),
# wl-clipboard (the "insert clipboard text" paste fallback), and a JDK to build
# the agent. Names differ per distro; failures warn rather than abort so a box
# that already has them (or uses an unlisted PM) still installs.
# `|| true` because detect_pm returns non-zero when none of apt/dnf/zypper/pacman
# is present, and a bare assignment from a command substitution propagates that
# under set -e — aborting the install before the "no supported package manager"
# warning below ever runs.
PM="$(detect_pm || true)"

case "$PM" in
  dnf)     DEPS=(xdpyinfo xrandr xwininfo python3-gobject pipewire-gstreamer gstreamer1-plugins-base wl-clipboard); JDK_PKG=java-latest-openjdk-devel ;;
  apt-get) DEPS=(x11-utils x11-xserver-utils python3-gi gir1.2-gstreamer-1.0 gstreamer1.0-pipewire gstreamer1.0-plugins-base wl-clipboard); JDK_PKG=default-jdk ;;
  pacman)  DEPS=(xorg-xdpyinfo xorg-xrandr xorg-xwininfo python-gobject gst-plugin-pipewire gst-plugins-base wl-clipboard); JDK_PKG=jdk-openjdk ;;
  zypper)  DEPS=(xdpyinfo xrandr xwininfo python3-gobject gstreamer-plugins-pipewire gstreamer-plugins-base wl-clipboard); JDK_PKG=java-21-openjdk-devel ;;
  *)       DEPS=(); JDK_PKG="" ;;
esac

# Backstage pre-pins an admin toolset in the dash; install what the box lacks so
# those launchers work. Best-effort and Fedora-named (dnf) — on another distro
# the missing ones simply stay unpinned. Only the GUIs GNOME does not ship by
# default; the two custom terminal launchers need nothing extra.
BACKSTAGE_TOOLS=()
if [ "$BACKSTAGE" -eq 1 ] && [ "$PM" = "dnf" ]; then
  BACKSTAGE_TOOLS=(nautilus ptyxis gnome-disk-utility dconf-editor gnome-logs
                   gnome-system-monitor firewall-config gnome-text-editor)
fi

if [ "${DREAMCONNECT_SKIP_DEPS:-}" = "1" ]; then
  echo ">> skipping dependency install (DREAMCONNECT_SKIP_DEPS=1)"
elif [ -n "$PM" ]; then
  echo ">> installing dependencies via $PM"
  pm_install "${DEPS[@]}" >/dev/null 2>&1 \
    || echo "!! some dependencies failed via $PM; install manually: ${DEPS[*]}"
  if [ "${#BACKSTAGE_TOOLS[@]}" -gt 0 ]; then
    echo ">> installing the backstage admin toolset via $PM"
    pm_install "${BACKSTAGE_TOOLS[@]}" >/dev/null 2>&1 \
      || echo "!! some backstage tools failed via $PM; the dash will just skip the missing ones"
  fi
else
  echo "!! no supported package manager (apt/dnf/zypper/pacman) found."
  echo "   Ensure these are installed: xdpyinfo xrandr xwininfo, python3 + GObject"
  echo "   introspection, GStreamer PipeWire + base plugins, wl-clipboard, a JDK."
fi

# --- build the agent if not already built -----------------------------------
AGENT_JAR="$HERE/agent/target/dist/dreamconnect-agent.jar"
if [ ! -f "$AGENT_JAR" ]; then
  if ! command -v javac >/dev/null 2>&1; then
    echo ">> javac not found; installing a JDK (${JDK_PKG:-none})"
    [ -n "$JDK_PKG" ] && pm_install "$JDK_PKG" >/dev/null 2>&1 || true
    command -v javac >/dev/null 2>&1 \
      || die "javac is required to build the agent; install a JDK (17+) and re-run"
  fi
  echo ">> building agent"
  run_capturing "building the agent" bash "$HERE/agent/build.sh" \
    || die "agent build failed; see the build output above"
fi

# --- deploy files -----------------------------------------------------------
# Root-owned, not group/other-writable on purpose: anyone able to write the
# agent jar gets root code execution inside the ScreenConnect JVM, and anyone
# able to write the daemon script runs code in the desktop session. Keep these
# paths root:root and non-writable by others.
echo ">> deploying to $INSTALL_DIR"
install -d -o root -g root -m 0755 "$INSTALL_DIR" "$INSTALL_DIR/runtime"
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_daemon.py" "$INSTALL_DIR/runtime/"
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect-backstage-env.sh" "$INSTALL_DIR/runtime/"
# Run as root by the ScreenConnect unit's ExecStartPre= (backstage, #102).
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_wait_ready.py" "$INSTALL_DIR/runtime/"
# The session-switch CLI (backstage <-> on-demand user sessions). Only useful in
# backstage mode — it repoints SC between the backstage account and a user's
# session — so it is deployed and put on PATH only there.
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect-session" "$INSTALL_DIR/runtime/"
# dreamconnect-session sources this for the registry writers, so it has to be
# on the box, not just in a checkout.
install -o root -g root -m 0644 "$HERE/install-lib.sh" "$INSTALL_DIR/install-lib.sh"
# Driven by dreamconnect-register@.service; also runnable by hand for a one-off.
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect-register.sh" "$INSTALL_DIR/runtime/"
# Driven by dreamconnect-foreground.service, which only a backstage install enables.
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_foreground.py" "$INSTALL_DIR/runtime/"
# The session supervisor, run by dreamconnect-sessiond.service, and the module it
# imports its decisions from. Deployed in both modes, like the unit, so turning
# the supervisor on is a `systemctl enable --now` and never a missing file (#113).
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_sessiond.py" "$INSTALL_DIR/runtime/"
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_discovery.py" "$INSTALL_DIR/runtime/"
# Greeter mode: the module the daemon imports lazily under --greeter, and the
# script that provisions the local RDP listener. Deployed in both modes on the
# same rule as the supervisor (#113), so greeter mode stays an opt-in at run
# time (`provision enable`, then `--greeter`) and never a ModuleNotFoundError
# (#116). Deploying them enables nothing, and python-xlib stays off the
# dependency path because the import is still lazy.
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect_greeter.py" "$INSTALL_DIR/runtime/"
install -o root -g root -m 0755 "$HERE/runtime/dreamconnect-greeter-provision.sh" "$INSTALL_DIR/runtime/"
if [ "$BACKSTAGE" -eq 1 ]; then
  ln -sf "$INSTALL_DIR/runtime/dreamconnect-session" /usr/local/bin/dreamconnect-session
fi
install -o root -g root -m 0644 "$AGENT_JAR" "$INSTALL_DIR/dreamconnect-agent.jar"

# --- host fix: broken-:1 display skip wrapper -------------------------------
# ScreenConnect detects screen geometry with xdpyinfo/xrandr/xwininfo (installed
# above). On hosts whose Xwayland :1 hangs X probes, that freezes the session
# periodically, so we shadow those tools with a wrapper that fails :1 probes
# instantly and passes everything else through. See host-fixes/ for the why.
echo ">> installing broken-display skip wrapper"
install -m 0755 "$HERE/host-fixes/xprobe-skip-broken-display.sh" \
  /usr/local/bin/.dc-xprobe-wrapper
for t in xdpyinfo xrandr xwininfo xrdb xdotool; do ln -sf .dc-xprobe-wrapper "/usr/local/bin/$t"; done

# --- user daemon service ----------------------------------------------------
# One unit template serves both modes; what differs is the session the daemon
# hangs off and how it is told to capture.
#   classic   — a real logged-in session:   graphical-session.target, --monitor
#   backstage — our own headless shell:     dreamconnect-backstage.service, --virtual
# graphical-session.target is never reached by a spawned headless shell, so the
# backstage daemon must depend on the shell unit itself.
if [ "$BACKSTAGE" -eq 1 ]; then
  SESSION_UNIT="dreamconnect-backstage.service"
  # --display reads ${DISPLAY} from the unit's EnvironmentFile, written by the
  # publisher once the headless shell's Xwayland is up: a backstage display
  # number is not knowable at install time. Without it the daemon answers
  # UNKNOWN and the agent cannot match this session to a picker entry.
  DAEMON_ARGS="--virtual $BACKSTAGE_RES --display \${DISPLAY} --label '[Backstage]'"
else
  SESSION_UNIT="graphical-session.target"
  DAEMON_ARGS="--monitor $MONITOR"
fi

# Which sessions EXIST — /run/dreamconnect/sessions — is written only by
# dreamconnect-register@<uid>.service, so that an entry's lifetime is a
# session's. It is a different fact from /run/dreamconnect/active, which records
# only which account the client is currently pointed at.

# The frame is scoped by uid: /dev/shm is sticky, so a frame left behind by an
# install under a different account cannot be unlinked by this one — every write
# fails with EACCES and the operator sees a frozen desktop (#27). Hit for real
# when a box is switched to a display-host account.
SHM_PATH="/dev/shm/dreamconnect.frame.$USER_UID"
# Drop the legacy unscoped frame from a pre-uid-scoping install, so it doesn't
# sit in /dev/shm forever owned by whoever ran that install.
rm -f /dev/shm/dreamconnect.frame

echo ">> installing user service"
install -d -o "$USER_NAME" "$USER_HOME/.config/systemd/user"
sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
    -e "s#@SESSION_UNIT@#$SESSION_UNIT#g" \
    -e "s#@SHM_PATH@#$SHM_PATH#g" \
    -e "s#@DAEMON_ARGS@#$DAEMON_ARGS#g" \
    "$HERE/systemd/dreamconnect-daemon.service" \
    > "$USER_HOME/.config/systemd/user/dreamconnect-daemon.service"
chown "$USER_NAME:" "$USER_HOME/.config/systemd/user/dreamconnect-daemon.service"

# The registration unit is a SYSTEM unit: the registry it writes must be
# root-owned, or the agent ignores it wholesale.
echo ">> installing session registration unit"
sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
    "$HERE/systemd/dreamconnect-register@.service" \
    > /etc/systemd/system/dreamconnect-register@.service

# Session discovery. The attach template is started per uid by the supervisor,
# never enabled: which accounts will log in is not knowable at install time, and
# that is precisely what discovery exists to solve. Both are installed even when
# the supervisor is not enabled, so `systemctl start dreamconnect-sessiond` is
# all that turning it on later requires.
echo ">> installing session discovery units"
sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
    "$HERE/systemd/dreamconnect-attach@.service" \
    > /etc/systemd/system/dreamconnect-attach@.service
sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
    "$HERE/systemd/dreamconnect-sessiond.service" \
    > /etc/systemd/system/dreamconnect-sessiond.service
# Installed in both modes, enabled only in backstage (below), so that switching a
# box between modes is an enable or a disable and never a missing file.
sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
    "$HERE/systemd/dreamconnect-foreground.service" \
    > /etc/systemd/system/dreamconnect-foreground.service
systemctl daemon-reload

if [ "$BACKSTAGE" -eq 1 ]; then
  echo ">> installing backstage session unit (headless gnome-shell, ${BACKSTAGE_RES})"
  sed -e "s#@INSTALL_DIR@#$INSTALL_DIR#g" \
      -e "s#@WAYLAND_DISPLAY@#$BACKSTAGE_WAYLAND_DISPLAY#g" \
      "$HERE/systemd/dreamconnect-backstage.service" \
      > "$USER_HOME/.config/systemd/user/dreamconnect-backstage.service"
  chown "$USER_NAME:" "$USER_HOME/.config/systemd/user/dreamconnect-backstage.service"
fi

loginctl enable-linger "$USER_NAME"
# enable-linger starts user@$USER_UID.service in the background; the systemctl
# --user calls below need its bus to exist first (issue #24).
wait_for_user_bus "$USER_UID" \
  || die "the user bus for $USER_NAME (uid $USER_UID) never came up after 'loginctl enable-linger'; check 'systemctl status user@$USER_UID.service'"
# A prior install identity (e.g. a migration off/onto a
# DREAMCONNECT_HOST_ACCOUNT, issue #35) can leave the frame file under
# /dev/shm owned by a uid this daemon never runs as; the sticky bit means an
# unprivileged daemon can never clear that itself (issue #27). Reclaim it here
# while still root, before the daemon's own O_CREAT ever runs.
reclaim_stale_shm_frame "/dev/shm/dreamconnect.frame" "$USER_UID"
"${RUN_USER[@]}" systemctl --user daemon-reload
# `enable --now` does nothing to an already-running unit, so a re-run would leave
# the previous ExecStart live — the new unit file on disk, the old daemon in
# memory. Enable for boot, then restart to actually apply this run's changes.
if [ "$BACKSTAGE" -eq 1 ]; then
  # The daemon is WantedBy the backstage unit, so starting the shell pulls the
  # daemon up with it — and does so again at every boot, with nobody logged in.
  "${RUN_USER[@]}" systemctl --user enable dreamconnect-daemon.service
  "${RUN_USER[@]}" systemctl --user enable dreamconnect-backstage.service
  "${RUN_USER[@]}" systemctl --user restart dreamconnect-backstage.service
else
  "${RUN_USER[@]}" systemctl --user enable dreamconnect-daemon.service
  "${RUN_USER[@]}" systemctl --user restart dreamconnect-daemon.service
fi

# --- register this session ---------------------------------------------------
# The agent only considers sessions root has registered, so an unregistered
# session never appears in the picker. Registration is a unit rather than a step
# here because /run is tmpfs: an entry written now is gone after a reboot, and a
# backstage session that is up but unregistered gets REFUSED rather than shown.
# Enabling it re-registers on every boot; starting it registers this one now.
# The unit waits for the display the session publishes, so it does not matter
# that Xwayland may not have picked a number yet.
#
# Backstage only. A classic install has no display publisher, so registration
# could never succeed there — it would burn the wait, fail, and fail again on
# every boot. It is also unnecessary: a classic box has one session, so an
# absent registry means the agent uses the configured shm/socket, which is
# exactly what it did before any of this existed.
if [ "$BACKSTAGE" -eq 1 ]; then
  echo ">> enabling session registration for $USER_NAME (uid $USER_UID)"
  systemctl enable "dreamconnect-register@$USER_UID.service"
  systemctl restart "dreamconnect-register@$USER_UID.service" \
    || echo "!! registration failed; ScreenConnect will not offer this session yet"
fi

# --- autologin session to the front (#104) -----------------------------------
# A backstage box whose GDM is configured for autologin can boot with that
# session running behind the greeter, where the picker never offers it. The unit
# brings it to the front at boot, and only when GDM's own config has autologin
# on; it never edits that config.
#
# Enabled, never started: install time is not boot, and activating a session now
# could switch the console away from the human sitting at it. Not fatal either
# way: the bridge is fully installed without it. A classic install disables it,
# so a box moved off backstage stops doing it.
if [ "$BACKSTAGE" -eq 1 ]; then
  systemctl enable dreamconnect-foreground.service \
    || echo "!! could not enable dreamconnect-foreground.service; an autologin session may boot behind the greeter"
else
  systemctl disable dreamconnect-foreground.service 2>/dev/null || true
fi

# --- session supervisor (#115) -----------------------------------------------
# Puts every live login in the picker (dreamconnect-sessiond: logind in, attach@
# and register@ per uid out). Run only on a backstage install with a host
# account, which is the one mode where it is safe:
#
#   * The supervisor learns the backstage uid from HOST_ACCOUNT in install.state,
#     and write_install_state runs only when a host account is set. On plain
#     backstage it would see the backstage uid's registry entry with no logind
#     session behind it and release it, deregistering the session this install
#     exists to provide (host_account() in dreamconnect_sessiond.py).
#   * A classic install already serves the user's session with
#     dreamconnect-daemon; the supervisor would start a second daemon on it.
#
# Started here, after install.state and after the backstage registration above,
# so its first reconcile already knows which entry is not its own. Restarted,
# not `enable --now`, so a re-run replaces the supervisor in memory. Never fatal:
# the bridge and the backstage session are complete without it. Every other mode
# stops and disables it, so a box moved off this mode stops reconciling at once
# rather than deregistering its backstage session at the next pass.
if [ "$BACKSTAGE" -eq 1 ] && [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ]; then
  echo ">> enabling the session supervisor (console logins appear in the picker)"
  systemctl enable dreamconnect-sessiond.service \
    || echo "!! could not enable dreamconnect-sessiond.service; console logins will not appear in the picker after a reboot"
  systemctl restart dreamconnect-sessiond.service \
    || echo "!! could not start dreamconnect-sessiond.service; console logins will not appear in the picker until it runs"
else
  systemctl disable --now dreamconnect-sessiond.service 2>/dev/null || true
fi

# --- ScreenConnect drop-in --------------------------------------------------
# Backstage sessions are named "[Backstage]" in the operator's picker (and the
# agent then hides every other display, so it is the only, first entry); a
# classic install keeps SC's own labelling.
if [ "$BACKSTAGE" -eq 1 ]; then
  # label: name the picker entry. logonttl: a backstage display never changes, so
  # cache SC's periodic display probe for 5 min instead of re-running its slow
  # runuser/xauth shell every ~6 s (which stalls input each time).
  AGENT_EXTRA=",label=[Backstage],logonttl=300"
else
  AGENT_EXTRA=""
fi
# Capture-loop tuning: lift ScreenConnect's fixed 50 ms / 20 fps frame-interval
# ceiling (see spikes/SPIKE_ENCODER_KNOBS.md). Measured on a 6-core box at 720p:
# 20.0 fps stock -> 62 fps at maxfps=60, for ~2% guest CPU. Backstage runs on
# dedicated hardware, so it defaults to 60 (a 60 Hz display shows no more anyway);
# a classic install stays stock so a human's machine is never pushed harder
# without asking. DREAMCONNECT_FPS overrides either way; 0 = stock (disable).
: "${DREAMCONNECT_FPS:=$([ "$BACKSTAGE" -eq 1 ] && echo 60 || echo 0)}"
case "$DREAMCONNECT_FPS" in
  ''|*[!0-9]*) die "DREAMCONNECT_FPS must be a non-negative integer, got '$DREAMCONNECT_FPS'" ;;
esac
if [ "$DREAMCONNECT_FPS" -gt 0 ]; then
  AGENT_EXTRA="$AGENT_EXTRA,maxfps=$DREAMCONNECT_FPS"
  echo ">> capture tuning: maxfps=$DREAMCONNECT_FPS (lifts SC's stock 20 fps ceiling)"
fi
if [ -n "$SC_UNIT" ]; then
  echo ">> installing agent drop-in on $SC_UNIT"
  # Backstage also gets the start wait (#102): ScreenConnect starts on boot
  # before the backstage shell and daemon, and must not read the display env or
  # resolve its session until they are up. The restart below runs that wait too,
  # so it can take up to its timeout when the daemon is not up yet.
  install_sc_dropins "/etc/systemd/system/$SC_UNIT.d" "$HERE/systemd" "$INSTALL_DIR" \
      "$USER_UID" "$SHM_PATH" "$AGENT_EXTRA" "$BACKSTAGE" \
    || die "could not write the ScreenConnect drop-ins under /etc/systemd/system/$SC_UNIT.d"
  systemctl daemon-reload
  systemctl restart "$SC_UNIT"
else
  echo "!! no connectwisecontrol-*.service found; skipping agent injection."
  echo "   Set JAVA_TOOL_OPTIONS manually per systemd/dreamconnect-agent.conf."
fi

# --- display-host extras: idle/lock -----------------------------------------
# The install-state record was written earlier, right after the account was
# resolved, so a failure here is still reverted by --uninstall.
if [ -n "${DREAMCONNECT_HOST_ACCOUNT:-}" ]; then
  echo ">> disabling idle/lock for $USER_NAME (locking or idle-suspend kills the remote session — see ROADMAP.md H6)"
  configure_no_idle_lock "$USER_NAME" "$USER_HOME"
  # The drop-in above only reaches `systemd --user` at manager start, and the
  # manager has been running since enable-linger, so push DCONF_PROFILE into the
  # live one too (issue #26). Non-fatal: this is the redundant half — the
  # environment.d drop-in is on disk either way — so a manager that refuses
  # set-environment must warn, not abort an otherwise-complete install.
  push_dconf_environment "$USER_NAME" "$USER_UID" \
    || echo "!! could not push DCONF_PROFILE into $USER_NAME's running user manager — the environment.d drop-in is still in place and applies at the next manager start, so reboot to pick up the idle/lock settings"
  if [ "${DREAMCONNECT_HOST_ACCOUNT_SUDO:-}" = "1" ]; then
    echo ">> granting passwordless sudo to $USER_NAME (DREAMCONNECT_HOST_ACCOUNT_SUDO=1)"
    if grant_host_account_sudo "$USER_NAME"; then
      echo "   SECURITY: anything running in the backstage desktop can become root without a password."
      echo "   ScreenConnect already has a root channel, so this adds a second path, not a first one."
    else
      # Not fatal: everything else is installed and working, and a box whose
      # backstage desktop merely lacks sudo is still a usable bridge.
      echo "!! could not grant sudo to $USER_NAME — the rest of the install succeeded; see the error above"
    fi
  fi
fi

# --- reboot survival ---------------------------------------------------------
# Backstage is how an unattended box survives a reboot: the lingering user
# manager brings the headless session (and the daemon with it) up at boot, with
# nobody logged in and the greeter untouched.
#
# GDM autologin used to be the answer here. It existed only to manufacture a
# graphical session so the bridge had something to attach to — never to make the
# login screen viewable, which Mutter forbids outright. Backstage creates that
# session directly, so the workaround, its GDM edit and its unlocked console are
# all gone. See git history if it ever needs resurrecting.
if [ "$BACKSTAGE" -eq 1 ]; then
  echo ">> backstage: the bridge comes up at boot from the lingering user manager."
  echo "   the greeter stays up and no session is ever auto-unlocked."
  echo
  echo "   NOTE: the backstage desktop is a PRIVATE session, not the console user's."
  echo "   To see what a logged-in user sees, install without DREAMCONNECT_BACKSTAGE=1"
  echo "   and have the user log in."
else
  echo "!! attended install: the bridge follows $USER_NAME's graphical session, so it"
  echo "   only runs while they are logged in and will NOT survive a reboot on its own."
  echo "   Re-run with DREAMCONNECT_BACKSTAGE=1 for an unattended box."
fi
