#!/bin/bash
# IDrive container entrypoint (IDrive for Linux 3.18+)
#  - keeps everything IDrive needs on the config volume (/opt/IDriveForLinux/idriveIt)
#      IDrive 3.18 stores its account data in ~/.config/idrive, so /root/.config is a
#      link to .config on the volume
#  - moves settings from IDrive 3.17 and older (user_profile/...) to the 3.18 layout,
#      after saving a copy, instead of letting IDrive's own migration delete the originals
#  - starts the IDrive cron service (which starts the dashboard) without the interactive menu
#  - restarts cron if it dies (gives up after 5 attempts) and logs dashboard state changes
set -u

IDRIVE_BIN="/opt/IDriveForLinux/bin"
IDRIVE_IT="/opt/IDriveForLinux/idriveIt"
CFG_LINK_TARGET="$IDRIVE_IT/.config"
CFG="$CFG_LINK_TARGET/idrive"
DEFAULTS="/opt/idriveIt.defaults"
CHECK_INTERVAL="${IDRIVE_CHECK_INTERVAL:-60}"

log() { echo "[$(date '+%F %T')] $*"; }

log "IDrive for Linux container starting ($(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown OS}"), IDrive $(cat /opt/idrive-version 2>/dev/null || echo unknown))"

# --- Timezone (configurable from the Unraid template) ----------------------
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/$TZ" ]; then
    ln -snf "/usr/share/zoneinfo/$TZ" /etc/localtime && echo "$TZ" > /etc/timezone
fi

# --- Seed / refresh the persistent volume -----------------------------------
mkdir -p "$IDRIVE_IT"
if ! touch "$IDRIVE_IT/.write-test" 2>/dev/null; then
    log "ERROR: $IDRIVE_IT is not writable. Map it Read/Write to /mnt/user/appdata/idrive."
    exit 4
fi
rm -f "$IDRIVE_IT/.write-test"
# Copy anything missing from the image defaults (never overwrites your data)
cp -an "$DEFAULTS/." "$IDRIVE_IT/" 2>/dev/null
# The transfer engines must match the installed package version, so always refresh them
for f in "$DEFAULTS"/idevsutil*; do
    [ -f "$f" ] && cp -f "$f" "$IDRIVE_IT/"
done

# --- ~/.config/idrive on the volume --------------------------------------------
mkdir -p "$CFG"
if [ "$(readlink /root/.config 2>/dev/null)" != "$CFG_LINK_TARGET" ]; then
    if [ -d /root/.config ] && [ ! -L /root/.config ]; then
        cp -an /root/.config/. "$CFG_LINK_TARGET/" 2>/dev/null
        rm -rf /root/.config
    fi
    ln -sfn "$CFG_LINK_TARGET" /root/.config
fi
# IDrive 3.18 encrypts its settings with the machine ID when one exists; without one the
# settings stay readable after the container is recreated or moved to another host.
rm -f /etc/machine-id /var/lib/dbus/machine-id
# Links used by the pre-3.18 image; IDrive 3.18 no longer uses them
rm -f /etc/idrivecron /etc/idrivecrontab.json

# --- Move settings from IDrive 3.17 and older ------------------------------------
migrate_old_layout() {
    local old="$IDRIVE_IT/user_profile" stamp acct name dest f b
    [ -d "$old" ] || return 0
    stamp=$(date +%Y%m%d-%H%M%S)
    log "Found settings from IDrive 3.17 or older; moving them to the IDrive 3.18 layout"

    # 1. Safety copy of the settings (logs and files over 4 MB left out)
    if (cd "$IDRIVE_IT" && find user_profile cache idrivecrontab.json -type f -size -4M \
            -not -path '*/LOGS/*' 2>/dev/null | tar -czf "settings-before-3.18-$stamp.tar.gz" -T - 2>/dev/null); then
        log "Saved a copy of the old settings in $IDRIVE_IT/settings-before-3.18-$stamp.tar.gz"
    else
        log "WARNING: could not save a copy of the old settings; continuing (originals are kept)"
    fi

    # 2. Account folders: user_profile/root/<account> -> .config/idrive/<account> (rename, same volume)
    for acct in "$old"/root/*/; do
        [ -d "$acct" ] || continue
        acct="${acct%/}"; name="$(basename "$acct")"; dest="$CFG/$name"
        if [ -e "$dest" ]; then
            mkdir -p "$IDRIVE_IT/replaced-$stamp"
            mv "$dest" "$IDRIVE_IT/replaced-$stamp/" && log "Moved existing $dest to replaced-$stamp/"
        fi
        mv "$acct" "$dest" && log "Moved account folder $name"
    done
    if [ -d "$old/root/.trace" ] && [ ! -e "$CFG/.trace" ]; then
        mv "$old/root/.trace" "$CFG/.trace"
    fi

    # 3. Login and client settings: cache/* -> .config/idrive/cache/ (copied; cache/version stays;
    #    anything already there is set aside in replaced-<date>/cache)
    mkdir -p "$CFG/cache"
    for f in "$IDRIVE_IT"/cache/*; do
        [ -e "$f" ] || continue
        b="$(basename "$f")"
        [ "$b" = version ] && continue
        if [ -e "$CFG/cache/$b" ]; then
            mkdir -p "$IDRIVE_IT/replaced-$stamp/cache"
            mv "$CFG/cache/$b" "$IDRIVE_IT/replaced-$stamp/cache/"
        fi
        cp -a "$f" "$CFG/cache/"
    done

    # 4. Schedule
    if [ -s "$IDRIVE_IT/idrivecrontab.json" ] && [ ! -e "$CFG/idrivecrontab.json" ]; then
        cp -a "$IDRIVE_IT/idrivecrontab.json" "$CFG/idrivecrontab.json"
    fi

    # 5. Park the old folder so IDrive's own migration (copy, then delete) never touches it
    mv "$old" "$IDRIVE_IT/user_profile.pre-3.18-$stamp"
    log "Old folder kept as $IDRIVE_IT/user_profile.pre-3.18-$stamp (delete it once backups run fine)"

    # 6. Let IDrive correct the paths saved in its settings (nothing is left for it to move)
    chown -R root:root "$CFG_LINK_TARGET" 2>/dev/null
    if (cd "$IDRIVE_BIN" && timeout 120 ./idrive --utilities MIGRATETOHOME </dev/null >"$CFG/.migrate-$stamp.log" 2>&1); then
        log "Settings moved to the IDrive 3.18 layout"
    else
        log "Settings moved; IDrive's path update reported a problem (see $CFG/.migrate-$stamp.log). If backups fail, log in again with ./idrive"
    fi
}
migrate_old_layout

# IDrive 3.18 skips a schedule or login file that root does not own
chown -R root:root "$CFG_LINK_TARGET" 2>/dev/null

# --- Service management --------------------------------------------------------
account_configured() { /usr/local/bin/idrive-has-account; }

CRON_FAILS=0
MAX_CRON_RESTARTS=5
DASH_REPORTED=""

# The IDrive cron service starts the dashboard itself ("idrive --dashboard")
cron_running()      { pgrep -f -- 'idrive --cron' >/dev/null; }
dashboard_running() { pgrep -f -- 'idrive --dashboard|python/dashboard' >/dev/null; }

start_cron() {
    cron_running && { CRON_FAILS=0; return; }
    if [ "$CRON_FAILS" -ge "$MAX_CRON_RESTARTS" ]; then
        return   # already gave up; error was logged once
    fi
    CRON_FAILS=$((CRON_FAILS + 1))
    log "Starting IDrive cron service (attempt $CRON_FAILS/$MAX_CRON_RESTARTS)"
    (cd "$IDRIVE_BIN" && nohup "$IDRIVE_BIN/idrive" --cron >/dev/null 2>&1 &)
    sleep 20
    if ! cron_running && [ "$CRON_FAILS" -ge "$MAX_CRON_RESTARTS" ]; then
        log "ERROR: IDrive cron service keeps exiting. Open the console and run ./idrive to check the account; restart the container afterwards."
    fi
}

report_dashboard() {
    if dashboard_running; then
        [ "$DASH_REPORTED" = up ] || log "IDrive dashboard service is running"
        DASH_REPORTED=up
    else
        [ "$DASH_REPORTED" = down ] || log "IDrive dashboard service is not running (it is started by the cron service; check the account login with ./idrive)"
        DASH_REPORTED=down
    fi
}

stop_all() {
    log "Stopping IDrive services"
    pkill -TERM -f -- 'idrive --dashboard|python/dashboard' 2>/dev/null
    pkill -TERM -f "$IDRIVE_BIN/idrive" 2>/dev/null
    sleep 3
    exit 0
}
trap stop_all SIGTERM SIGINT

if account_configured; then
    log "Existing IDrive account found in $CFG"
else
    log "No IDrive account configured yet. Open the container console and run:"
    log "  cd $IDRIVE_BIN && ./idrive    (log in, then set your backup set)"
fi

# --- Supervise ----------------------------------------------------------------
while true; do
    if account_configured; then
        start_cron
        report_dashboard
    fi
    sleep "$CHECK_INTERVAL" &
    wait $!
done
