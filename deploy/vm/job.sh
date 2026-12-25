#!/usr/bin/env bash
# Runs a data job against the local db with the deployed API image. These used to run on GitHub
# Actions, which cannot reach the db on this VM. Run as root:
#
#   /srv/docker/sgw-api/job.sh weekly-osm        # sgw-job-weekly-osm.timer, Mon 04:00 SGT
#   /srv/docker/sgw-api/job.sh monthly-imports   # sgw-job-monthly-imports.timer, 1st 05:00 SGT
#   /srv/docker/sgw-api/job.sh levels-backfill   # by hand, once after the level_order migration
#   /srv/docker/sgw-api/job.sh seed              # by hand: migrate + full load from committed files
#
# The CLI connects with the api env (DATABASE_URL = sgw_app, DML only), except `seed`, which runs
# `prisma migrate deploy` as the owner first. Imports cache downloads under data/raw, so each run
# gets a writable copy of the clone's data/ (the image's filesystem is read-only).
set -euo pipefail

DIR=/srv/docker/sgw-api
REPO="$DIR/src/backend"
WORK=/var/oled/sgw-jobs
MIGRATE_ENV=/etc/sgw/sgw-migrate.env

job=${1:?usage: job.sh weekly-osm|monthly-imports|levels-backfill|seed}
case "$job" in
  weekly-osm) steps=('import:osm' 'recompute-scores') ;;
  monthly-imports) steps=('import:datagov --dataset all' 'import:wikidata' 'recompute-scores') ;;
  levels-backfill) steps=('levels:backfill') ;;
  seed) steps=('all --offline') ;;
  *) echo "unknown job: $job" >&2; exit 2 ;;
esac

cd "$DIR"
exec 9> /run/sgw-jobs.lock
flock -w 3600 9 || { echo "another job held the lock for an hour" >&2; exit 1; }

rm -rf "$WORK/data"
install -d -m 0750 "$WORK"
cp -r "$REPO/data" "$WORK/data"
chown -R 1800:1800 "$WORK/data"

cli() {
  # shellcheck disable=SC2086 # the step string is split into CLI arguments on purpose
  docker compose run --rm --no-deps -T -v "$WORK/data:/app/data" api node dist/cli.js $1 </dev/null
}

if [ "$job" = seed ]; then
  echo "== prisma migrate deploy"
  docker compose run --rm --no-deps -T --env-from-file "$MIGRATE_ENV" api node_modules/.bin/prisma migrate deploy </dev/null
fi
for step in "${steps[@]}"; do
  echo "== $step"
  cli "$step"
done
echo "== $job done"
