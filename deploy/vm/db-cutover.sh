#!/usr/bin/env bash
# One-time move of the production database from Neon to the `db` container on this VM.
# Run as root ON THE VM (see README.md, "Database"):
#
#   /srv/docker/sgw-api/src/backend/deploy/vm/db-cutover.sh            # newest R2 backup
#   /srv/docker/sgw-api/src/backend/deploy/vm/db-cutover.sh --dump /path/sgw-....sql.gz
#   /srv/docker/sgw-api/src/backend/deploy/vm/db-cutover.sh --rollback # API back on Neon
#
# What it does, stopping at the first failure (nothing is switched until the restore checks out):
#   1. fast-forwards the clone to origin/main and installs compose.yml, deploy.sh and the systemd units
#   2. creates /etc/sgw/sgw-backup.env (masked prompt for the R2 backup token) and the db passwords
#   3. starts `db`, creates the roles sgw_owner (owns the schema, runs migrations) and sgw_app (DML only)
#   4. restores the dump as sgw_owner in one transaction and checks the row counts
#   5. keeps the Neon env files as *.neon, points DATABASE_URL / DIRECT_URL at db:5432, restarts api
#   6. enables the backup and import timers and takes a first backup
# Re-running is safe: secrets are kept, and the restore is skipped once the database has data.
# Secrets are never printed.
set -euo pipefail

DIR=/srv/docker/sgw-api
REPO="$DIR/src/backend"
ETC=/etc/sgw
API_ENV="$ETC/sgw-api.env"
MIGRATE_ENV="$ETC/sgw-migrate.env"
DB_ENV="$ETC/sgw-db.env"
ROLES_ENV="$ETC/sgw-db-roles.env"
BACKUP_ENV="$ETC/sgw-backup.env"
BACKUP_DIR=/var/oled/sgw-backups
AWS_CLI_IMAGE=amazon/aws-cli:2.44.8@sha256:907b541299a1205cec6fb80ac7c4aec3c7bff7159b1cf5e2241a03fe253e60a1

say() { printf '\n== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"

mode=restore dump=""
case "${1:-}" in
  "") ;;
  --dump) dump=${2:?--dump needs a file}; [ -f "$dump" ] || die "no such file: $dump" ;;
  --rollback) mode=rollback ;;
  *) die "usage: $0 [--dump <file.sql.gz> | --rollback]" ;;
esac

cd "$DIR"

if [ "$mode" = rollback ]; then
  for f in "$API_ENV" "$MIGRATE_ENV"; do
    [ -f "$f.neon" ] || die "$f.neon is missing: nothing to roll back to"
  done
  say "Restoring the Neon env files and restarting api (db keeps running, its data is untouched)"
  install -m 0600 -o root -g root "$API_ENV.neon" "$API_ENV"
  install -m 0600 -o root -g root "$MIGRATE_ENV.neon" "$MIGRATE_ENV"
  docker compose up -d --force-recreate --no-deps api
  echo "Done. The API is on Neon again. The backup timer still dumps the local db; stop it with"
  echo "  systemctl disable --now sgw-db-backup.timer"
  exit 0
fi

as_owner() { sudo -u sgw-api "$@"; }
gen_secret() { openssl rand -hex 24; }
# Reads KEY from an env file without sourcing it (values never reach the terminal).
env_get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }
# Replaces (or adds) KEY=value in an env file, keeping mode 0600 and every other line.
env_set() {
  local file=$1 key=$2 value=$3 tmp
  tmp=$(mktemp "$file.XXXXXX")
  { grep -v "^$key=" "$file" || true; printf '%s=%s\n' "$key" "$value"; } > "$tmp"
  chmod 0600 "$tmp"; chown root:root "$tmp"; mv "$tmp" "$file"
}
env_del() {
  local file=$1 key=$2 tmp
  grep -q "^$key=" "$file" || return 0
  tmp=$(mktemp "$file.XXXXXX")
  grep -v "^$key=" "$file" > "$tmp" || true
  chmod 0600 "$tmp"; chown root:root "$tmp"; mv "$tmp" "$file"
}
psql_su() { docker compose exec -T db psql -X -q -U postgres -v ON_ERROR_STOP=1 "$@"; }

# --- 1. code -------------------------------------------------------------------------------------
say "Updating the clone to origin/main"
as_owner git -C "$REPO" fetch origin main
as_owner git -C "$REPO" log --oneline HEAD..origin/main
read -r -p "Fast-forward to these commits? [y/N] " ok
[[ $ok == y ]] || exit 1
as_owner git -C "$REPO" merge --ff-only origin/main
grep -q '^  db:' "$REPO/deploy/vm/compose.yml" || die "the clone's compose.yml has no db service yet: push it first"

install -m 0644 "$REPO/deploy/vm/compose.yml" "$DIR/compose.yml"
install -m 0750 "$REPO/deploy/vm/deploy.sh" "$DIR/deploy.sh"
install -m 0750 "$REPO/deploy/vm/db-backup.sh" "$DIR/db-backup.sh"
install -m 0750 "$REPO/deploy/vm/job.sh" "$DIR/job.sh"
install -m 0644 "$REPO"/deploy/vm/systemd/* /etc/systemd/system/
systemctl daemon-reload

# --- 2. secrets ----------------------------------------------------------------------------------
if [ ! -s "$BACKUP_ENV" ]; then
  say "R2 backup credentials (the same token as the R2_BACKUP_* GitHub secrets; input is hidden)"
  read -r -p "R2 account id: " r2_account
  read -r -p "Backup bucket [sgw-backups]: " r2_bucket
  read -r -s -p "R2_BACKUP_ACCESS_KEY_ID: " r2_key; echo
  read -r -s -p "R2_BACKUP_SECRET_ACCESS_KEY: " r2_secret; echo
  [ -n "$r2_account" ] && [ -n "$r2_key" ] && [ -n "$r2_secret" ] || die "all R2 values are required"
  ( umask 077
    cat > "$BACKUP_ENV" <<EOF
BUCKET=${r2_bucket:-sgw-backups}
R2_ENDPOINT=https://$r2_account.r2.cloudflarestorage.com
AWS_ACCESS_KEY_ID=$r2_key
AWS_SECRET_ACCESS_KEY=$r2_secret
AWS_DEFAULT_REGION=auto
AWS_REQUEST_CHECKSUM_CALCULATION=when_required
AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
EOF
  )
  unset r2_key r2_secret
fi
chown root:root "$BACKUP_ENV"; chmod 0600 "$BACKUP_ENV"

aws() {
  docker run --rm --env-file "$BACKUP_ENV" -v "$BACKUP_DIR:/work" -w /work "$AWS_CLI_IMAGE" \
    --endpoint-url "$(env_get "$BACKUP_ENV" R2_ENDPOINT)" "$@"
}
install -d -m 0700 "$BACKUP_DIR"
BUCKET=$(env_get "$BACKUP_ENV" BUCKET)
say "Checking the R2 token can list s3://$BUCKET/db/"
aws s3 ls "s3://$BUCKET/db/" | tail -n 3

if [ ! -s "$DB_ENV" ]; then
  ( umask 077; printf 'POSTGRES_PASSWORD=%s\n' "$(gen_secret)" > "$DB_ENV" )
fi
if [ ! -s "$ROLES_ENV" ]; then
  ( umask 077; printf 'SGW_OWNER_PASSWORD=%s\nSGW_APP_PASSWORD=%s\n' "$(gen_secret)" "$(gen_secret)" > "$ROLES_ENV" )
fi
chown root:root "$DB_ENV" "$ROLES_ENV"; chmod 0600 "$DB_ENV" "$ROLES_ENV"
OWNER_PW=$(env_get "$ROLES_ENV" SGW_OWNER_PASSWORD)
APP_PW=$(env_get "$ROLES_ENV" SGW_APP_PASSWORD)

# --- 3. db + roles -------------------------------------------------------------------------------
say "Starting db"
docker compose up -d db
for _ in $(seq 1 60); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' sgw-api-db-1 2>/dev/null)" = healthy ] && break
  sleep 2
done
[ "$(docker inspect -f '{{.State.Health.Status}}' sgw-api-db-1)" = healthy ] \
  || { docker compose logs --tail 40 db; die "db did not become healthy"; }

say "Creating roles sgw_owner and sgw_app"
# Passwords go through stdin, never argv. Hex passwords need no quoting.
psql_su -d postgres <<SQL
DO \$\$ BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'sgw_owner') THEN CREATE ROLE sgw_owner LOGIN; END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'sgw_app') THEN CREATE ROLE sgw_app LOGIN; END IF;
END \$\$;
ALTER ROLE sgw_owner WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$OWNER_PW';
ALTER ROLE sgw_app WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD '$APP_PW';
ALTER DATABASE sgw OWNER TO sgw_owner;
REVOKE ALL ON DATABASE sgw FROM PUBLIC;
GRANT CONNECT, TEMPORARY ON DATABASE sgw TO sgw_app;
SQL
psql_su -d sgw <<'SQL'
ALTER SCHEMA public OWNER TO sgw_owner;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO sgw_app;
ALTER DEFAULT PRIVILEGES FOR ROLE sgw_owner IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO sgw_app;
ALTER DEFAULT PRIVILEGES FOR ROLE sgw_owner IN SCHEMA public
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO sgw_app;
SQL

# --- 4. data -------------------------------------------------------------------------------------
count() { psql_su -d sgw -Atc "SELECT count(*) FROM $1"; }
has_data=$(psql_su -d sgw -Atc "SELECT to_regclass('public.\"Toilet\"') IS NOT NULL")
if [ "$has_data" = t ]; then
  say "The database already has a schema: skipping the restore ($(count '"Toilet"') toilets)"
else
  if [ -z "$dump" ]; then
    name=$(aws s3 ls "s3://$BUCKET/db/" | awk '$4 ~ /^sgw-.*\.sql\.gz$/ {print $4}' | sort | tail -n 1)
    [ -n "$name" ] || die "no backups in s3://$BUCKET/db/"
    say "Downloading db/$name"
    aws s3 cp "s3://$BUCKET/db/$name" "/work/$name" --only-show-errors
    dump="$BACKUP_DIR/$name"
  fi
  say "Checking $dump"
  gzip -t "$dump"
  gzip -dc "$dump" | tail -n 5 | grep -q 'PostgreSQL database dump complete' || die "dump has no completion trailer"
  say "Restoring as sgw_owner (one transaction: any error leaves the database empty)"
  gzip -dc "$dump" | docker compose exec -T db psql -X -q -U sgw_owner -d sgw -v ON_ERROR_STOP=1 -1 >/dev/null
  psql_su -d sgw <<'SQL'
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO sgw_app;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA public TO sgw_app;
ANALYZE;
SQL
fi

toilets=$(count '"Toilet"'); venues=$(count '"Venue"'); users=$(count '"User"')
applied=$(count '_prisma_migrations WHERE finished_at IS NOT NULL')
unfinished=$(count '_prisma_migrations WHERE finished_at IS NULL')
newest=$(psql_su -d sgw -Atc 'SELECT max("createdAt") FROM "CheckIn"' 2>/dev/null || echo '?')
echo "Toilet=$toilets Venue=$venues User=$users migrations=$applied unfinished=$unfinished newest_checkin=$newest"
[ "$toilets" -gt 0 ] && [ "$venues" -gt 0 ] && [ "$applied" -gt 0 ] && [ "$unfinished" -eq 0 ] \
  || die "restored database looks wrong; the API is still on Neon"

# The app role must not be able to change the schema.
# PGPASSWORD reaches the container through the environment, not the docker command line.
export PGPASSWORD="$APP_PW"
if docker compose exec -T -e PGPASSWORD db \
    psql -X -q -h 127.0.0.1 -U sgw_app -d sgw -c 'CREATE TABLE sgw_app_probe (id int)' >/dev/null 2>&1; then
  psql_su -d sgw -c 'DROP TABLE IF EXISTS sgw_app_probe' >/dev/null
  die "sgw_app can create tables: check the grants"
fi
docker compose exec -T -e PGPASSWORD db \
  psql -X -q -h 127.0.0.1 -U sgw_app -d sgw -Atc 'SELECT count(*) FROM "Toilet"' >/dev/null \
  || die "sgw_app cannot read over TCP with its password"
unset PGPASSWORD

# --- 5. switch -----------------------------------------------------------------------------------
say "Pointing the API at db:5432 (Neon env files kept as *.neon)"
[ -f "$API_ENV.neon" ] || install -m 0600 -o root -g root "$API_ENV" "$API_ENV.neon"
[ -f "$MIGRATE_ENV.neon" ] || install -m 0600 -o root -g root "$MIGRATE_ENV" "$MIGRATE_ENV.neon"
env_set "$API_ENV" DATABASE_URL "postgresql://sgw_app:$APP_PW@db:5432/sgw"
env_del "$API_ENV" DIRECT_URL
env_del "$API_ENV" DATABASE_URL_UNPOOLED
env_set "$MIGRATE_ENV" DIRECT_URL "postgresql://sgw_owner:$OWNER_PW@db:5432/sgw"
unset OWNER_PW APP_PW

say "prisma migrate deploy as sgw_owner (expect: no pending migrations)"
docker compose run --rm --no-deps -T --env-from-file "$MIGRATE_ENV" api node_modules/.bin/prisma migrate deploy

say "Restarting api and tunnel"
docker compose up -d --force-recreate api
docker compose up -d
for _ in $(seq 1 30); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' sgw-api-api-1 2>/dev/null)" = healthy ] && break
  sleep 2
done
docker compose exec -T api node -e "fetch('http://127.0.0.1:4000/health').then(async r=>{console.log(r.status, await r.text());process.exit(r.ok?0:1)},e=>{console.error(e);process.exit(1)})" \
  || die "/health is not ok: roll back with $0 --rollback"

# --- 6. timers + first backup --------------------------------------------------------------------
say "Enabling timers and taking a first backup"
systemctl enable --now sgw-db-backup.timer sgw-job-weekly-osm.timer sgw-job-monthly-imports.timer
systemctl start sgw-db-backup.service
systemctl --no-pager --lines 0 status sgw-db-backup.service || true
journalctl -u sgw-db-backup.service -n 6 --no-pager
systemctl list-timers --no-pager 'sgw-*'

say "Done. The API now runs on the local db. Neon is untouched (rollback: $0 --rollback)."
