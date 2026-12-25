#!/usr/bin/env bash
# Manual, reviewed deploy of origin/main. Run as root from anywhere; see README.md.
set -euo pipefail

DIR=/srv/docker/sgw-api
REPO="$DIR/src/backend"
MIGRATE_ENV=/etc/sgw/sgw-migrate.env
cd "$DIR"

as_owner() { sudo -u sgw-api "$@"; }

as_owner git -C "$REPO" fetch origin main
last="$(cat .deployed-sha 2>/dev/null || true)"
echo "Deployed: ${last:-none}"
as_owner git -C "$REPO" log --oneline "${last:-HEAD~5}..origin/main"
as_owner git -C "$REPO" diff --stat "${last:-HEAD}" origin/main
read -r -p "Review the commits above. Continue? [y/N] " ok
[[ $ok == y ]] || exit 1

as_owner git -C "$REPO" merge --ff-only origin/main
GIT_SHA="$(as_owner git -C "$REPO" rev-parse HEAD)"
export GIT_SHA

docker compose build api
# The migrate step runs with --no-deps, so the database must already be up and healthy.
docker compose up -d --wait db
# Migrate with the new image before the new process serves traffic (same order as vercel-build).
# Only this step gets the owner credential (DIRECT_URL); the running service never sees it.
docker compose run --rm --no-deps --env-from-file "$MIGRATE_ENV" api node_modules/.bin/prisma migrate deploy
docker compose run --rm --no-deps api node dist/sync-badges.js
docker compose up -d api
# Pick up changes to the copied scripts and units that came with this commit.
install -m 0750 "$REPO/deploy/vm/db-backup.sh" "$DIR/db-backup.sh"
install -m 0750 "$REPO/deploy/vm/job.sh" "$DIR/job.sh"
install -m 0644 "$REPO"/deploy/vm/systemd/* /etc/systemd/system/
systemctl daemon-reload
echo "$GIT_SHA" > .deployed-sha
docker compose ps
