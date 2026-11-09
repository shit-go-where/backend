# Running the API on a VM

An always-on alternative to Vercel: the API runs as a locked-down container from the repo's
`Dockerfile`, and a Cloudflare Tunnel (`cloudflared`) is the only way in. Nothing listens on a host
port.

## Layout on the host

| Path | Owner / mode | Contents |
|---|---|---|
| `/etc/sgw/sgw-api.env` | `root:root 0600` | runtime env (see the env table in the main README). `NODE_ENV=production`, `TRUSTED_INGRESS=cloudflare`, `DATABASE_URL` = the app role's **pooled** URL. No `DIRECT_URL` |
| `/etc/sgw/sgw-migrate.env` | `root:root 0600` | `DIRECT_URL=` the database owner's **direct** (non-pooled) URL, only. Passed to the migrate step alone |
| `/etc/sgw/sgw-tunnel.env` | `root:root 0600` | `TUNNEL_TOKEN=...` only |
| `/srv/docker/sgw-api/compose.yml` | `root:root 0644` | copy of `deploy/vm/compose.yml` |
| `/srv/docker/sgw-api/deploy.sh` | `root:root 0750` | copy of `deploy/vm/deploy.sh` |
| `/srv/docker/sgw-api/src/backend` | `sgw-api` | clone of this repo |

Keep the env files out of any home directory and out of the repo.

## One-time setup (root)

```bash
useradd -r -u 1800 -U -d /nonexistent -s /usr/sbin/nologin sgw-api   # same UID/GID as the image
install -d -m 0755 /srv/docker/sgw-api /srv/docker/sgw-api/src
install -d -o sgw-api -g sgw-api /srv/docker/sgw-api/src/backend
sudo -u sgw-api git clone https://github.com/shit-go-where/backend.git /srv/docker/sgw-api/src/backend
# deploy.sh runs git as sgw-api, but `docker compose build` and root shells read the clone too;
# without this git refuses a root-run command on it with "dubious ownership".
git config --system --add safe.directory /srv/docker/sgw-api/src/backend
install -d -m 0700 /etc/sgw
install -m 0600 /dev/null /etc/sgw/sgw-api.env      # then fill in
install -m 0600 /dev/null /etc/sgw/sgw-migrate.env  # then fill in
install -m 0600 /dev/null /etc/sgw/sgw-tunnel.env   # then fill in
cp /srv/docker/sgw-api/src/backend/deploy/vm/compose.yml /srv/docker/sgw-api/
install -m 0750 /srv/docker/sgw-api/src/backend/deploy/vm/deploy.sh /srv/docker/sgw-api/
```

In the Cloudflare dashboard create a tunnel, put its token in `sgw-tunnel.env`, and route the
public hostname to `http://api:4000`.

## Deploy

```bash
/srv/docker/sgw-api/deploy.sh          # first time, then: docker compose up -d (starts the tunnel)
```

The script fetches `origin/main`, shows the commits and diff since the last deployed SHA and asks
before going on. It then builds the image, runs `prisma migrate deploy` with the new image (the only
step given `sgw-migrate.env`, via `docker compose run --env-from-file`, which needs Docker Compose
2.24 or newer), syncs badges, restarts `api` and records the SHA in `.deployed-sha`.

On an older Compose without `run --env-from-file`, run the migrate step with plain Docker instead:

```bash
docker run --rm --network sgw-api_sgw --read-only --tmpfs /tmp --cap-drop ALL \
  --security-opt no-new-privileges --user 1800:1800 \
  --env-file /etc/sgw/sgw-api.env --env-file /etc/sgw/sgw-migrate.env \
  sgw-api:latest node_modules/.bin/prisma migrate deploy
```

## Checks

- `curl https://<api-host>/health/live` is 200 and reports the deployed commit.
- `curl https://<api-host>/health` is 200 (database reachable).
- `curl -I https://<api-host>/docs` is 404 (Swagger is off in production unless `API_DOCS=true`).
- `docker compose ps` shows `api` as healthy (the image has a `HEALTHCHECK` on `/health/live`).

Rollback: `git -C src/backend checkout <previous-sha>` as `sgw-api`, then
`GIT_SHA=<previous-sha> docker compose build api && docker compose up -d api`. Migrations are not
rolled back automatically, so keep them backwards compatible. Run
`git -C src/backend checkout main` (as `sgw-api`) before the next `deploy.sh`.
