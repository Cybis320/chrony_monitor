#!/bin/bash
# Daily auto-updater for chrony-monitor (run as root by the systemd timer).
#
# Pulls the latest code into the /opt checkout and, only when the relevant
# root-owned files actually changed, refreshes them. It deliberately does NOT
# rewrite /etc/chrony/chrony.conf — that would wipe the live tempcomp
# calibration — and does NOT restart the monitor: the running TUI notices the
# new commit and re-execs itself.

set -euo pipefail

ENV_FILE="/etc/chrony-monitor/update.env"
if [ -f "$ENV_FILE" ]; then
    # shellcheck disable=SC1090
    . "$ENV_FILE"
fi

REPO_DIR="${REPO_DIR:-/opt/chrony_monitor}"
MONITOR_USER="${MONITOR_USER:-}"

log() { echo "[chrony-monitor-update] $1"; }

if [ ! -d "$REPO_DIR/.git" ]; then
    log "No git checkout at $REPO_DIR — nothing to update"
    exit 0
fi

BRANCH="$(git -C "$REPO_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
OLD="$(git -C "$REPO_DIR" rev-parse HEAD)"

# A failed fetch is not a reason to skip the verification pass below: repairing
# runtime artifacts needs no network, only the checkout that's already here, and
# an offline station is exactly the one that can least afford to stay broken.
# It does make the run exit non-zero at the end, so a station that has stopped
# updating shows up as a failed unit instead of logging "up to date" forever.
FAILED=0
if [ -n "${UPDATE_REEXEC_OLD:-}" ]; then
    # Re-exec'd by the copy of this script that did the pull (see below): the
    # checkout is already current, and the run is judged from where it started.
    OLD="$UPDATE_REEXEC_OLD"
    FAILED="${UPDATE_REEXEC_FAILED:-0}"
elif git -C "$REPO_DIR" fetch --quiet origin "$BRANCH"; then
    git -C "$REPO_DIR" reset --hard --quiet "origin/$BRANCH"
elif git -C "$REPO_DIR" ls-remote --exit-code --heads origin >/dev/null 2>&1 \
     && ! git -C "$REPO_DIR" ls-remote --exit-code --heads origin "$BRANCH" >/dev/null 2>&1; then
    # Origin answers but the branch is gone (a merged feature branch the station
    # was provisioned from). Retrying it can never succeed; move to the default.
    DEFAULT="$(git -C "$REPO_DIR" ls-remote --symref origin HEAD 2>/dev/null \
        | awk '/^ref:/ { sub("refs/heads/", "", $2); print $2 }')"
    DEFAULT="${DEFAULT:-main}"
    log "branch $BRANCH no longer exists on origin — switching to $DEFAULT"
    if git -C "$REPO_DIR" fetch --quiet origin "$DEFAULT"; then
        git -C "$REPO_DIR" checkout --quiet --force -B "$DEFAULT" FETCH_HEAD
        git -C "$REPO_DIR" branch --quiet --set-upstream-to="origin/$DEFAULT" 2>/dev/null || true
        BRANCH="$DEFAULT"
    else
        log "git fetch of $DEFAULT failed — verifying runtime artifacts against the current checkout"
        FAILED=1
    fi
else
    log "git fetch failed — verifying runtime artifacts against the current checkout"
    FAILED=1
fi
NEW="$(git -C "$REPO_DIR" rev-parse HEAD)"

# The pull may have replaced this very script, but bash goes on executing the
# copy it opened, so install steps the new commit adds would wait a whole tick.
# Hand over to the new copy instead; it skips the fetch and inherits OLD and
# FAILED. Only once per run: the new copy sees UPDATE_REEXEC_OLD set.
if [ -z "${UPDATE_REEXEC_OLD:-}" ] && [ "$OLD" != "$NEW" ] \
   && ! git -C "$REPO_DIR" diff --quiet "$OLD" "$NEW" -- scripts/update.sh; then
    log "update.sh changed — handing over to the new version"
    UPDATE_REEXEC_OLD="$OLD" UPDATE_REEXEC_FAILED="$FAILED" \
        exec bash "$REPO_DIR/scripts/update.sh"
fi

if [ "$OLD" = "$NEW" ]; then
    log "Already up to date ($NEW) — verifying runtime artifacts"
else
    log "Updated $OLD -> $NEW on $BRANCH"
fi
chmod +x "$REPO_DIR"/scripts/*.sh "$REPO_DIR"/install 2>/dev/null || true

# Deliberately no early exit when OLD==NEW: every install below is gated on
# whether the installed artifact still matches the checkout, so this run is also
# the repair pass: an install that failed, or a piece someone removed, is put
# back on the next tick. (New install steps no longer depend on it: the re-exec
# above runs them on the tick that delivers them.)
CHANGED="$(git -C "$REPO_DIR" diff --name-only "$OLD" "$NEW")"
changed() { echo "$CHANGED" | grep -qx "$1"; }

# Gate installs on content, not on `changed` or on mere existence. `changed` is
# empty on a verifying tick, and an existence test can't see a copy that is
# present but stale — which is what a failed install leaves behind, since every
# install here ends in `|| true`. Note this means a hand-edit to a managed file
# is reverted on the next tick; these are fleet-managed artifacts.
stale() { ! cmp -s "$1" "$2"; }
stale_tree() { ! diff -rq -x '__pycache__' -x '*.pyc' "$1" "$2" >/dev/null 2>&1; }

# Refresh the tempcomp helper + sudoers rule. setup-tempcomp-sudo.sh installs
# the helper at /usr/local/bin, so comparing against that covers both it and the
# sudoers rule it authorizes.
if stale "$REPO_DIR/scripts/apply-tempcomp.sh" /usr/local/bin/apply-tempcomp.sh; then
    log "apply-tempcomp.sh out of date — refreshing helper and sudoers"
    CHRONY_MONITOR_USER="$MONITOR_USER" \
        bash "$REPO_DIR/scripts/setup-tempcomp-sudo.sh" || log "sudo setup refresh failed"
fi

# Grant the chronyc queries behind the monitor's Serving line, on stations
# installed before it existed.
if ! grep -qF "/usr/bin/chronyc serverstats" /etc/sudoers.d/chrony-monitor 2>/dev/null; then
    log "chronyc sudoers rules missing — adding"
    CHRONY_MONITOR_USER="$MONITOR_USER" \
        bash "$REPO_DIR/scripts/setup-serving-sudo.sh" || log "chronyc sudo setup failed"
fi

# ldattach left util-linux for util-linux-extra in Ubuntu 25.04; a station
# installed before the installer knew that has no serial PPS at all.
PPS_RESTART=0
if ! command -v ldattach >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
    log "ldattach missing — installing util-linux-extra"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y -qq util-linux-extra >/dev/null 2>&1 \
       && command -v ldattach >/dev/null 2>&1; then
        PPS_RESTART=1
    else
        log "could not install util-linux-extra — serial PPS stays unavailable"
    fi
fi

# Refresh the serial-PPS init helper.
if stale "$REPO_DIR/scripts/init-serial-pps.sh" /usr/local/bin/init-serial-pps.sh; then
    log "init-serial-pps.sh out of date — reinstalling"
    install -m 0755 -o root -g root \
        "$REPO_DIR/scripts/init-serial-pps.sh" /usr/local/bin/init-serial-pps.sh || true
fi

# Refresh systemd service units and reload if any changed.
RELOAD=0
if stale "$REPO_DIR/systemd/serial-pps.service" /etc/systemd/system/serial-pps.service; then
    log "serial-pps.service out of date — reinstalling"
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/serial-pps.service" /etc/systemd/system/serial-pps.service || true
    RELOAD=1
fi

# ldattach has just appeared: let the PPS scan run for real, and have chronyd
# pick up the refclock it writes when it finds the port.
if [ "$PPS_RESTART" -eq 1 ] && systemctl is-enabled --quiet serial-pps.service 2>/dev/null; then
    [ "$RELOAD" -eq 1 ] && systemctl daemon-reload
    log "restarting serial-pps now that ldattach is installed"
    systemctl restart serial-pps.service || true
    if [ -f /etc/chrony/conf.d/gps-pps.conf ]; then
        systemctl try-restart gpsd.service chrony.service || true
    fi
fi

# Refresh the root-owned copy of the package that the boot resolver imports.
# Compares the whole package, not just tempcomp.py, so the resolver never
# imports a half-updated one.
RESOLVER_LIB="${RESOLVER_LIB:-/usr/local/lib/chrony-monitor}"
if stale_tree "$REPO_DIR/chrony_monitor" "$RESOLVER_LIB/chrony_monitor"; then
    log "refreshing root-owned resolver library"
    rm -rf "$RESOLVER_LIB/chrony_monitor"
    install -d -m 0755 -o root -g root "$RESOLVER_LIB" "$RESOLVER_LIB/chrony_monitor" || true
    install -m 0644 -o root -g root \
        "$REPO_DIR"/chrony_monitor/*.py "$RESOLVER_LIB/chrony_monitor/" || true
fi

# Install/refresh the stable tempcomp sensor resolver + boot service, and
# migrate any raw thermal_zone path in chrony.conf onto the stable symlink.
if stale "$REPO_DIR/scripts/update-tempcomp-symlink.sh" /usr/local/bin/update-tempcomp-symlink.sh \
   || stale "$REPO_DIR/systemd/chrony-tempcomp-sensor.service" /etc/systemd/system/chrony-tempcomp-sensor.service; then
    log "tempcomp sensor service out of date — reinstalling"
    install -m 0755 -o root -g root \
        "$REPO_DIR/scripts/update-tempcomp-symlink.sh" /usr/local/bin/update-tempcomp-symlink.sh || true
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/chrony-tempcomp-sensor.service" /etc/systemd/system/chrony-tempcomp-sensor.service || true
    systemctl daemon-reload
    systemctl enable chrony-tempcomp-sensor.service 2>/dev/null || true
    systemctl start chrony-tempcomp-sensor.service 2>/dev/null || true
    RELOAD=1
fi
# The input chronyd reads (smoothed temperature, or the sensor as fallback) and
# the timer that switches between them.
if stale "$REPO_DIR/scripts/update-tempcomp-input.sh" /usr/local/bin/update-tempcomp-input.sh \
   || stale "$REPO_DIR/systemd/chrony-tempcomp-input.service" /etc/systemd/system/chrony-tempcomp-input.service \
   || stale "$REPO_DIR/systemd/chrony-tempcomp-input.timer" /etc/systemd/system/chrony-tempcomp-input.timer; then
    log "tempcomp input switch out of date — reinstalling"
    install -m 0755 -o root -g root \
        "$REPO_DIR/scripts/update-tempcomp-input.sh" /usr/local/bin/update-tempcomp-input.sh || true
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/chrony-tempcomp-input.service" /etc/systemd/system/chrony-tempcomp-input.service || true
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/chrony-tempcomp-input.timer" /etc/systemd/system/chrony-tempcomp-input.timer || true
    systemctl daemon-reload
    /usr/local/bin/update-tempcomp-input.sh || true
    systemctl enable --now chrony-tempcomp-input.timer 2>/dev/null || true
    RELOAD=1
fi
# Idempotent: keeps the chronyd AppArmor allowance for the sensor node current
# (rewrites + reloads only when the managed block differs). Without it the
# stock Debian/Ubuntu profile denies the sensor and tempcomp is silently inert.
# Before the migration, so the chronyd it restarts can read the new input.
if [ -f "$REPO_DIR/scripts/setup-chronyd-apparmor.sh" ]; then
    bash "$REPO_DIR/scripts/setup-chronyd-apparmor.sh" || log "chronyd AppArmor setup failed"
fi

# Idempotent: repoints a raw-zone or stable-link tempcomp path to the input
# link once, no-ops thereafter.
if [ -x /usr/local/bin/update-tempcomp-symlink.sh ] && [ -f "$REPO_DIR/scripts/migrate-tempcomp-sensor.sh" ]; then
    bash "$REPO_DIR/scripts/migrate-tempcomp-sensor.sh" || log "tempcomp sensor migration skipped"
fi

# Idempotent: keeps chronyd serving NTP to the LAN (conf.d drop-in, applied to
# the running daemon without a restart). Restores it on stations provisioned
# before the drop-in existed, whose allow line install.sh wiped.
if [ -f "$REPO_DIR/scripts/setup-ntp-server.sh" ]; then
    bash "$REPO_DIR/scripts/setup-ntp-server.sh" || log "NTP server setup failed"
fi

# Self-update the updater's own units. (Not the script: ExecStart points into
# the checkout, which git already updated.)
if stale "$REPO_DIR/systemd/chrony-monitor-update.service" /etc/systemd/system/chrony-monitor-update.service \
   || stale "$REPO_DIR/systemd/chrony-monitor-update.timer" /etc/systemd/system/chrony-monitor-update.timer; then
    log "Updater units out of date — reinstalling"
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/chrony-monitor-update.service" /etc/systemd/system/chrony-monitor-update.service || true
    install -m 0644 -o root -g root \
        "$REPO_DIR/systemd/chrony-monitor-update.timer" /etc/systemd/system/chrony-monitor-update.timer || true
    RELOAD=1
fi

if [ "$RELOAD" -eq 1 ]; then
    systemctl daemon-reload
    systemctl enable --now chrony-monitor-update.timer 2>/dev/null || true
fi

# Keep the user's ~/source/CC_Utils/chrony_monitor (what the launcher and
# autostart run) on this commit. On installs that predate it, create it and
# repoint the launchers there, once. Every step there runs as MONITOR_USER.
if [ -f "$REPO_DIR/scripts/sync-user-checkout.sh" ]; then
    # Exit 2 is a deliberate skip (no monitor user, a non-git directory in the
    # way); anything else non-zero is a real failure.
    rc=0
    MONITOR_USER="$MONITOR_USER" bash "$REPO_DIR/scripts/sync-user-checkout.sh" || rc=$?
    if [ "$rc" -ne 0 ]; then
        log "user checkout not synced (see above)"
        [ "$rc" -eq 2 ] || FAILED=1
    fi
fi

# Warn (don't auto-run) if the full provisioner changed — re-running it would
# rewrite chrony.conf, so a human should decide.
if changed "scripts/install.sh"; then
    log "NOTE: install.sh changed; a manual re-provision may be warranted (it rewrites chrony.conf)"
fi

if [ "$OLD" != "$NEW" ]; then
    log "Update applied; running monitor will re-exec into the new code shortly"
else
    log "Runtime artifacts verified"
fi
exit "$FAILED"
