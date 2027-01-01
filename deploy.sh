#!/usr/bin/env bash
# Deploy the committed HEAD of this repository to the NAS.
#
#   ./deploy.sh [user@nas]
#
# Steps: upload HEAD -> keep a rollback point (image tag + copy of replaced files)
# -> build -> run the full test suite offline -> recreate the container
# -> wait for the health check. If tests fail, the running container is left
# untouched; if the new container is not healthy, the previous image and files
# are restored automatically.
#
# Site settings live in .deploy.env (git-ignored), for example:
#   DMECOM_HOST=admin@100.64.0.10
#   DMECOM_DIR=/volume1/docker/dmecom
# The NAS user needs passwordless sudo for docker. config.json, .env, state/
# and recording data on the NAS are never touched.
set -euo pipefail
cd "$(dirname "$0")"
[ -f .deploy.env ] && . ./.deploy.env

HOST=${1:-${DMECOM_HOST:-}}
DIR=${DMECOM_DIR:-/volume1/docker/dmecom}
DOCKER=${DMECOM_DOCKER:-/usr/local/bin/docker}
IMAGE=${DMECOM_IMAGE:-dmecom-nas:local}
CONTAINER=${DMECOM_CONTAINER:-dmecom-recorder}
KEEP=${DMECOM_KEEP_ROLLBACKS:-5}

[ -n "$HOST" ] || { echo "Usage: ./deploy.sh user@nas  (or set DMECOM_HOST in .deploy.env)" >&2; exit 2; }
if [ -n "$(git status --porcelain --untracked-files=no)" ] && [ "${DEPLOY_ALLOW_DIRTY:-}" != 1 ]; then
  echo "Uncommitted changes; commit first (or DEPLOY_ALLOW_DIRTY=1 to deploy HEAD anyway)." >&2; exit 1
fi
REV=$(git rev-parse --short HEAD)
STAMP=$(date +%Y%m%d-%H%M%S)
INCOMING=/tmp/dmecom-deploy-$STAMP.tar
echo "Deploying $REV ($(git log -1 --format=%s)) to $HOST:$DIR"

# Files once in the repository but gone from HEAD: unpacking alone would leave them on the NAS.
REMOVED=$(git log --diff-filter=D --name-only --format= HEAD -- '*.py' | sort -u | grep -E '^[A-Za-z0-9_]+\.py$' | while read -r f; do git cat-file -e "HEAD:$f" 2>/dev/null || echo "$f"; done | paste -sd, - || true)
git archive --format=tar HEAD -- . ':(exclude).github' | ssh "$HOST" "cat > '$INCOMING'"

ssh "$HOST" bash -s -- "$DIR" "$DOCKER" "$IMAGE" "$CONTAINER" "$REV" "$STAMP" "$INCOMING" "$KEEP" "$REMOVED" <<'REMOTE'
set -euo pipefail
DIR=$1 DOCKER=$2 IMAGE=$3 CONTAINER=$4 REV=$5 STAMP=$6 INCOMING=$7 KEEP=$8 REMOVED=${9:-}
D="sudo -n $DOCKER"
REPO=${IMAGE%%:*}
TAG=before-deploy-$STAMP
cd "$DIR"
mkdir -p .deploy
trap 'rm -f "$INCOMING"' EXIT
step(){ printf '\n== %s\n' "$*"; }

step "Rollback point $REPO:$TAG"
$D image inspect "$IMAGE" >/dev/null 2>&1 && $D tag "$IMAGE" "$REPO:$TAG"
existing=$({ tar -tf "$INCOMING" | grep -v '/$'; printf '%s\n' "$REMOVED" | tr , '\n' | sed '/^$/d'; } | while read -r f; do [ -e "$f" ] && printf '%s\n' "$f"; done || true)
if [ -n "$existing" ]; then printf '%s\n' "$existing" | tar -cf ".deploy/files-$TAG.tar" -T -; else tar -cf ".deploy/files-$TAG.tar" -T /dev/null; fi

restore_files(){
  tar -tf "$INCOMING" | grep -v '/$' | while read -r f; do tar -tf ".deploy/files-$TAG.tar" | grep -qxF "$f" || rm -f "$f"; done
  tar -xf ".deploy/files-$TAG.tar"
}
restore_image(){ $D image inspect "$REPO:$TAG" >/dev/null 2>&1 && $D tag "$REPO:$TAG" "$IMAGE"; }

step "Unpack $REV"
tar -xf "$INCOMING" --no-same-owner
# Already saved in files-$TAG.tar above, so a rollback brings them back.
printf '%s\n' "$REMOVED" | tr , '\n' | sed '/^$/d' | while read -r f; do [ ! -e "$f" ] || { rm -f "$f"; echo "removed $f"; }; done

step "Build"
if ! $D compose build; then restore_files; restore_image; echo "Build failed; files restored, container untouched." >&2; exit 1; fi

step "Tests (offline container)"
# 1 GB tmpfs: the backup code pauses below 512 MB free, which a smaller tmpfs would trip.
if ! $D run --rm --network none --user "$(id -u):$(id -g)" -e PYTHONDONTWRITEBYTECODE=1 \
     -v "$DIR":/src:ro --tmpfs /tmp:size=1g,mode=1777 "$IMAGE" \
     sh -c 'mkdir /tmp/w && cp /src/*.py /tmp/w/ && cd /tmp/w && timeout 900 python3 -m unittest discover -p "test_*.py"' \
     > ".deploy/tests-$STAMP.log" 2>&1; then
  tail -30 ".deploy/tests-$STAMP.log" >&2
  restore_files; restore_image
  echo "Tests failed; files and image restored, running container untouched. Log: $DIR/.deploy/tests-$STAMP.log" >&2; exit 1
fi
tail -3 ".deploy/tests-$STAMP.log"

step "Recreate container"
$D compose up -d
status=starting
for _ in $(seq 1 40); do
  status=$($D inspect -f '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null || echo missing)
  [ "$status" = healthy ] && break
  sleep 3
done
if [ "$status" != healthy ]; then
  echo "Container is $status; rolling back to $REPO:$TAG" >&2
  restore_files; restore_image; $D compose up -d --no-build
  exit 1
fi
echo "Healthy."
printf '%s %s %s\n' "$STAMP" "$REV" "$TAG" >> .deploy/history

step "Prune old rollback points (keep $KEEP)"
$D images "$REPO" --format '{{.Tag}}' | grep '^before-deploy-' | sort -r | tail -n +$((KEEP + 1)) | while read -r t; do $D rmi "$REPO:$t" >/dev/null && echo "removed image $REPO:$t"; done
ls -1 .deploy/files-before-deploy-*.tar 2>/dev/null | sort -r | tail -n +$((KEEP + 1)) | xargs -r rm -f
ls -1 .deploy/tests-*.log 2>/dev/null | sort -r | tail -n +$((KEEP + 1)) | xargs -r rm -f
REMOTE

echo "Done: $REV is live. To roll back, git revert the change and deploy again, or see README (部署與還原)."
