# restic binary from the official image, on a current Alpine base.
# Renovate tracks both FROM lines.
FROM restic/restic:0.20.0 AS restic

FROM alpine:3.25.0

RUN apk upgrade --no-cache \
 && apk add --no-cache ca-certificates curl sqlite tar tzdata

COPY --from=restic /usr/bin/restic /usr/bin/restic
COPY backup.sh /usr/local/bin/backup.sh
COPY restore-check.sh /usr/local/bin/restore-check.sh

# Runs as an unprivileged user by default; each backup CronJob sets runAsUser
# to the UID that owns its app's files (vaultwarden: 1000). The restore check
# reads no PVC and runs as this user, with command: restore-check.sh.
USER 10001

ENTRYPOINT ["/usr/local/bin/backup.sh"]
