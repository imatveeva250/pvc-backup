#!/bin/sh
# Check that the newest backup of one PVC can be restored and used.
#
# 1. Find the newest snapshot for RESTIC_HOST and RESTIC_TAG and check that it
#    is younger than MAX_AGE_HOURS.
# 2. Restore that snapshot into RESTORE_DIR (an emptyDir, never the app's PVC).
# 3. Check each SQLite database in SQLITE_DBS with PRAGMA integrity_check.
# 4. Run CHECK_SQL against the first database; it must return a number >= 1.
# 5. Check that each file in EXPECT_FILES exists and is not empty.
# 6. Ping healthchecks.io: /start at the beginning, success at the end,
#    /<exit code> if any step fails.
#
# Required: RESTIC_REPOSITORY, RESTIC_PASSWORD, RESTIC_TAG, and the
# AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY of the S3 bucket.
# Optional: HC_PING_URL, MAX_AGE_HOURS, SQLITE_DBS, CHECK_SQL, EXPECT_FILES
# (space-separated paths relative to the backed-up folder).

set -eu
# busybox ash supports pipefail; without it a failing first command in a pipe
# would go unnoticed
set -o pipefail

RESTORE_DIR="${RESTORE_DIR:-/restore}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-48}"
SQLITE_DBS="${SQLITE_DBS:-}"
CHECK_SQL="${CHECK_SQL:-}"
EXPECT_FILES="${EXPECT_FILES:-}"
HC_PING_URL="${HC_PING_URL:-}"

: "${RESTIC_REPOSITORY:?not set}"
: "${RESTIC_PASSWORD:?not set}"
: "${RESTIC_TAG:?not set}"

# Same host name as backup.sh, so we look at the snapshots it wrote.
HOST="${RESTIC_HOST:-veneticapi}"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }

fail() {
    log "CHECK FAILED: $*"
    exit 1
}

ping_hc() {
    [ -n "$HC_PING_URL" ] || return 0
    curl -fsS -m 10 --retry 3 -o /dev/null "${HC_PING_URL}$1" || log "healthchecks ping $1 failed"
}

on_exit() {
    code=$?
    if [ "$code" -ne 0 ]; then
        log "restore check FAILED with exit code $code"
        ping_hc "/$code"
    fi
}
trap on_exit EXIT

ping_hc "/start"

# 1. Newest snapshot and its age.
# --latest 1 with our host and tag gives a JSON list with one snapshot (or an
# empty list). We need two fields from it: its id and its time.
log "looking for the newest snapshot (host $HOST, tag $RESTIC_TAG)"
json="$(restic snapshots --json --latest 1 --host "$HOST" --tag "$RESTIC_TAG")"
id="$(printf '%s' "$json" | sed -n 's/.*"short_id":"\([0-9a-f]*\)".*/\1/p')"
time="$(printf '%s' "$json" | sed -n 's/.*"time":"\([^"]*\)".*/\1/p')"
[ -n "$id" ] || fail "no snapshot found"

# restic writes the time in the backup pod's time zone. The pods run in UTC, so
# it ends in Z, for example 2026-11-29T02:30:03.415906129Z. Anything else means
# something changed: stop instead of guessing.
case "$time" in
    ????-??-??T??:??:??*Z) ;;
    *) fail "snapshot $id has a time this script can't read: '$time'" ;;
esac
# "2026-11-29T02:30:03..." -> "2026-11-29 02:30:03", then seconds since 1970.
snap_epoch="$(date -u -d "$(echo "$time" | cut -c1-19 | tr T ' ')" +%s)"
now_epoch="$(date -u +%s)"
age_hours=$(( (now_epoch - snap_epoch) / 3600 ))
log "newest snapshot is $id from $time, $age_hours hours old"
[ "$age_hours" -lt "$MAX_AGE_HOURS" ] \
    || fail "snapshot $id is $age_hours hours old, limit is $MAX_AGE_HOURS"

# 2. Restore exactly that snapshot (not "latest": a backup finishing in the
# meantime would make us restore a snapshot we didn't check the age of).
# backup.sh backs up the folder /stage, so ":/stage" restores its contents
# straight into RESTORE_DIR.
log "restoring $id into $RESTORE_DIR"
restic restore "$id:/stage" --target "$RESTORE_DIR"

# 3. Every database must be intact.
for db in $SQLITE_DBS; do
    [ -f "$RESTORE_DIR/$db" ] || fail "database $db is missing from the snapshot"
    result="$(sqlite3 "$RESTORE_DIR/$db" "PRAGMA integrity_check;")"
    [ "$result" = "ok" ] || fail "integrity check failed for $db: $result"
    log "database $db: integrity ok"
done

# 4. The data must be there, not just a valid empty database.
if [ -n "$CHECK_SQL" ]; then
    first_db="${SQLITE_DBS%% *}"
    count="$(sqlite3 "$RESTORE_DIR/$first_db" "$CHECK_SQL")"
    [ "$count" -ge 1 ] || fail "CHECK_SQL returned $count, expected at least 1"
    log "CHECK_SQL returned $count"
fi

# 5. Files the app can't work without.
for f in $EXPECT_FILES; do
    [ -s "$RESTORE_DIR/$f" ] || fail "expected file $f is missing or empty"
    log "file $f: present"
done

log "restore check finished"
ping_hc ""
