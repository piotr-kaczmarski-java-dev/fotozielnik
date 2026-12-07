#!/usr/bin/env bash
# Deploy a release (tag v*) on the server. Run by GitHub Actions over SSH (.github/workflows/deploy.yml) as the
# `deploy` user, whose key may run nothing but this script (forced command in ~deploy/.ssh/authorized_keys);
# the requested tag arrives in SSH_ORIGINAL_COMMAND. By hand:  sudo -u deploy deploy/deploy.sh v0.3.0
#
# 1. check out the tag (then re-run itself, so changes to this script apply to the same deploy),
# 2. rebuild postgres/garage (build cache: a no-op unless docker/ changed),
# 3. pull the app image CI built for the tag and pin it as APP_IMAGE in .env,
# 4. restart what changed (Caddy too, if the Caddyfile changed) and wait until every service is healthy.
# The app image is never built here: building on the small server was rejected (memory, roadmap 2026-11-22).
set -euo pipefail

IMAGE_REPO="ghcr.io/piotr-kaczmarski-java-dev/fotozielnik/app"
DEPLOY_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(dirname "$DEPLOY_DIR")"

log() { echo "[deploy $(date -u +%H:%M:%S)] $*"; }

if [[ "${1:-}" != "--apply" ]]; then
    TAG="${SSH_ORIGINAL_COMMAND:-${1:-}}"
    # Only a plain release tag; this is the one value the SSH client controls.
    if [[ ! "$TAG" =~ ^v[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.]+)?$ ]]; then
        echo "usage: deploy.sh <release tag, e.g. v0.3.0>; got '${TAG}'" >&2
        exit 2
    fi
    exec 9>"${TMPDIR:-/tmp}/fotozielnik-deploy.lock"
    flock -n 9 || { echo "another deploy is running" >&2; exit 1; }

    cd "$REPO_DIR"
    log "fetching $TAG (now at $(git describe --tags --always))"
    git fetch --quiet --force origin "refs/tags/$TAG:refs/tags/$TAG"
    # No --force: local edits on the server make the deploy fail loudly instead of disappearing.
    git -c advice.detachedHead=false checkout --quiet --detach "refs/tags/$TAG"
    exec "$DEPLOY_DIR/deploy.sh" --apply "$TAG"
fi

TAG="$2"
APP_IMAGE="$IMAGE_REPO:$TAG"
cd "$DEPLOY_DIR"

log "pulling $APP_IMAGE"
docker pull --quiet "$APP_IMAGE"

# Pin the image in .env, so a manual `docker compose up -d` later keeps running this release.
if grep -q '^APP_IMAGE=' .env; then
    sed -i "s|^APP_IMAGE=.*|APP_IMAGE=$APP_IMAGE|" .env
else
    printf '\nAPP_IMAGE=%s\n' "$APP_IMAGE" >> .env
fi

log "building postgres and garage images (cached unless docker/ changed)"
docker compose build --quiet postgres garage

log "starting $TAG"
docker compose up -d --no-build --remove-orphans --wait --wait-timeout 300

# Caddyfile is a single-file bind mount: git checkout replaces the file, the running container keeps the old one.
# Restart Caddy only when the config actually changed (a restart drops open connections for a second).
if ! docker compose exec -T caddy cat /etc/caddy/Caddyfile | cmp -s - Caddyfile; then
    log "Caddyfile changed: restarting caddy"
    docker compose restart caddy
fi

log "removing old app images"
docker images "$IMAGE_REPO" --format '{{.Repository}}:{{.Tag}}' | grep -vxF "$APP_IMAGE" | xargs -r docker rmi || true
docker image prune -f >/dev/null

log "done: $TAG is live"
docker compose ps --format 'table {{.Service}}\t{{.Status}}'
