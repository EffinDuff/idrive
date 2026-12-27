#!/bin/bash
# Unraid User Script: run an IDrive backup inside the iDrive container and
# send an Unraid notification with the result.
#
# Install: Settings > User Scripts > Add New Script > paste this file.
# Schedule: "Scheduled Daily" (Unraid runs daily scripts at 04:40) or Custom cron.
#
# Edit the two settings below if your container name or appdata path differ.

CONTAINER="iDrive"
APPDATA="/mnt/user/appdata/idrive"     # host path mapped to /opt/IDriveForLinux/idriveIt

# Unraid notification, filed under the event name "iDrive Backup"
notify() { /usr/local/emhttp/webGui/scripts/notify -e "iDrive Backup" -i "$1" -s "$2" -d "$3"; }

# Find the backup log folder automatically:
#   IDrive 3.18+:  .config/idrive/<account>/Backup/DefaultBackupSet/LOGS
#   IDrive <=3.17: user_profile/root/<account>/Backup/DefaultBackupSet/LOGS
LOGDIR=$(ls -d "$APPDATA"/.config/idrive/*/Backup/DefaultBackupSet/LOGS \
               "$APPDATA"/user_profile/*/*/Backup/DefaultBackupSet/LOGS 2>/dev/null | head -1)
if [ -z "$LOGDIR" ]; then
    notify alert "iDrive Backup FAILED" "No IDrive account/log folder found under $APPDATA"
    exit 1
fi

if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" != "true" ]; then
    notify alert "iDrive Backup FAILED" "Container $CONTAINER is not running"
    exit 1
fi

START=$(date +%s)
echo "$(date) starting IDrive backup"
OUT=$(mktemp)
# TERM=dumb stops IDrive's "tput: No value for $TERM" warning; sed strips colour codes
docker exec -e TERM=dumb "$CONTAINER" /bin/bash -c "cd /opt/IDriveForLinux/bin && ./idrive -b" 2>&1 \
    | sed 's/\x1b\[[0-9;]*m//g' | tee "$OUT"
RC=${PIPESTATUS[0]}
echo "$(date) idrive exited rc=$RC"

# IDrive exits 0 even when it refuses to run (logged out, or needs a re-login after
# an IDrive update), so check its output
MSG=$(grep -iE "account is not configured|version mismatch|reconfigure your account|RMSH is empty|not logged in" "$OUT" | head -1)
if [ -n "$MSG" ]; then
    rm -f "$OUT"
    notify alert "iDrive Backup FAILED - log in again" "$MSG Open the iDrive container console and run: cd /opt/IDriveForLinux/bin && ./idrive"
    exit 1
fi
rm -f "$OUT"

# Newest log written since this run started that has a final status in its name
LATEST=$(find "$LOGDIR" -newermt "@$START" -type f \
    \( -name "*_Success_*" -o -name "*_Failed_*" -o -name "*_Aborted_*" -o -name "*_Canceled_*" \) \
    | sort | tail -1)

if [ -z "$LATEST" ]; then
    notify alert "iDrive Backup UNKNOWN" "No completed log found after run start (rc=$RC)"
    exit 1
elif [[ "$LATEST" == *_Success_* ]]; then
    notify normal "iDrive Backup" "Completed: $(basename "$LATEST")"
else
    notify alert "iDrive Backup FAILED" "$(basename "$LATEST") (rc=$RC)"
    exit 1
fi
