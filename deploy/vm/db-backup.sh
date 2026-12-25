#!/usr/bin/env bash
# Nightly backup of the `db` container to R2. Run by sgw-db-backup.timer (19:00 UTC, 03:00 SGT) as
# root; also safe to run by hand. Same format and object names as the old GitHub Actions job, so
# scheduled.yml's `verify-backup` (which restores the newest object and pings the heartbeat) and
# docs/RUNBOOKS.md "Restore a backup" work unchanged:
#   plain SQL, pg_dump --no-owner --no-privileges, gzip'd, s3://$BUCKET/db/sgw-<UTC stamp>.sql.gz
# R2 keeps 30 days (never fewer than 7); /var/oled/sgw-backups keeps the newest 7 locally.
set -euo pipefail

DIR=/srv/docker/sgw-api
ENV_FILE=/etc/sgw/sgw-backup.env
LOCAL=/var/oled/sgw-backups
RETENTION_DAYS=30
KEEP_LOCAL=7
AWS_CLI_IMAGE=amazon/aws-cli:2.44.8@sha256:907b541299a1205cec6fb80ac7c4aec3c7bff7159b1cf5e2241a03fe253e60a1

env_get() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1; }
BUCKET=$(env_get BUCKET)
R2_ENDPOINT=$(env_get R2_ENDPOINT)
[ -n "$BUCKET" ] && [ -n "$R2_ENDPOINT" ] || { echo "BUCKET / R2_ENDPOINT missing in $ENV_FILE" >&2; exit 1; }
aws() {
  docker run --rm --env-file "$ENV_FILE" -v "$LOCAL:/work" -w /work "$AWS_CLI_IMAGE" \
    --endpoint-url "$R2_ENDPOINT" "$@"
}

install -d -m 0700 "$LOCAL"
cd "$DIR"
stamp=$(date -u +%Y-%m-%dT%H%MZ)
file="sgw-$stamp.sql.gz"
trap 'rm -f "$LOCAL/$file.partial"' EXIT

echo "Dumping to $LOCAL/$file"
docker compose exec -T db pg_dump -U postgres -d sgw --no-owner --no-privileges \
  | gzip -9 > "$LOCAL/$file.partial"
gzip -t "$LOCAL/$file.partial"
size=$(stat -c %s "$LOCAL/$file.partial")
[ "$size" -ge 1024 ] || { echo "dump is only $size bytes" >&2; exit 1; }
# A plain dump ends with this line; its absence means pg_dump was cut off.
gzip -dc "$LOCAL/$file.partial" | tail -n 5 | grep -q 'PostgreSQL database dump complete' \
  || { echo "dump has no completion trailer" >&2; exit 1; }
mv "$LOCAL/$file.partial" "$LOCAL/$file"
echo "Dump $file: $size bytes"

aws s3 cp "/work/$file" "s3://$BUCKET/db/$file" --only-show-errors
echo "Uploaded s3://$BUCKET/db/$file"

# Never leaves fewer than 7 backups, however old, so a long outage of the dump step cannot let the
# retention sweep eat the last good copies. Names carry a UTC stamp, so sort = age.
cutoff=$(date -u -d "$RETENTION_DAYS days ago" +%Y-%m-%d)
aws s3 ls "s3://$BUCKET/db/" \
  | awk '$4 ~ /^sgw-.*\.sql\.gz$/ {print $1, $4}' | sort -k2 | head -n -7 \
  | while read -r day key; do
      if [[ "$day" < "$cutoff" ]]; then
        echo "delete db/$key ($day)"
        aws s3 rm "s3://$BUCKET/db/$key" --only-show-errors </dev/null
      fi
    done

ls -1 "$LOCAL"/sgw-*.sql.gz | sort | head -n "-$KEEP_LOCAL" | xargs -r rm -f --
echo "Backup done"
