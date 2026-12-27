#!/usr/bin/env bash
#
# Build the latest upstream Nmail web client with this deployment's config and
# publish it to the nginx web root.
#
#   /opt/nmail/
#     config.env               <- deployment values (single source of truth)
#     apply-config.sh          <- rewrites upstream constants from config.env
#     update-build-deploy.sh   <- this file
#     src/                     <- upstream checkout, reset to origin/main each run
#
# Usage:  ./update-build-deploy.sh [--no-deploy] [--ref <branch|tag|commit>]
#
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${CONFIG_FILE:-$BASE_DIR/config.env}"

# shellcheck source=/dev/null
set -a
. "$CONFIG_FILE"
set +a

DO_DEPLOY=1
UPSTREAM_REF="${UPSTREAM_BRANCH:-main}"
while [ $# -gt 0 ]; do
  case "$1" in
    --no-deploy) DO_DEPLOY=0 ;;
    --ref) shift; UPSTREAM_REF="${1:?--ref needs a value}" ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

SRC_DIR="${SRC_DIR:-/opt/nmail/src}"
WEB_ROOT="${WEB_ROOT:-/usr/local/nginx/html/app.imap.li}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/nogringo/nostr-mail-client.git}"
FLUTTER_BIN="${FLUTTER_BIN:-/opt/flutter/bin/flutter}"
BUILD_DIR="$(dirname "$SRC_DIR")/build-web"

log() { printf '\n==> %s\n' "$*"; }

command -v git >/dev/null || { echo "git not found" >&2; exit 1; }
[ -x "$FLUTTER_BIN" ] || { echo "flutter not found: $FLUTTER_BIN (set FLUTTER_BIN in $CONFIG_FILE)" >&2; exit 1; }

# ---------------------------------------------------------------- 1. upstream
log "Fetching upstream (${UPSTREAM_REF})"
if [ -d "$SRC_DIR/.git" ]; then
  git -C "$SRC_DIR" remote set-url origin "$UPSTREAM_URL"
  git -C "$SRC_DIR" fetch --prune origin
else
  mkdir -p "$(dirname "$SRC_DIR")"
  git clone "$UPSTREAM_URL" "$SRC_DIR"
fi
git -C "$SRC_DIR" checkout --force --detach "origin/${UPSTREAM_REF}" 2>/dev/null \
  || git -C "$SRC_DIR" checkout --force --detach "$UPSTREAM_REF"
git -C "$SRC_DIR" reset --hard
git -C "$SRC_DIR" clean -fd -e .dart_tool -e .flutter-plugins-dependencies
UPSTREAM_COMMIT="$(git -C "$SRC_DIR" rev-parse --short HEAD)"
UPSTREAM_DATE="$(git -C "$SRC_DIR" log -1 --format=%cI)"
log "Upstream at ${UPSTREAM_COMMIT} (${UPSTREAM_DATE})"

# ------------------------------------------------------------------ 2. config
log "Applying deployment config"
bash "$BASE_DIR/apply-config.sh" --config "$CONFIG_FILE" --src "$SRC_DIR"

# ------------------------------------------------------------------- 3. build
log "Building web release"
(cd "$SRC_DIR/apps/nmail_standard" \
  && "$FLUTTER_BIN" pub get \
  && rm -rf "$BUILD_DIR" \
  && "$FLUTTER_BIN" build web --release --output "$BUILD_DIR")

# ------------------------------------------------------------------ 4. deploy
if [ "$DO_DEPLOY" -eq 1 ]; then
  log "Publishing to ${WEB_ROOT}"
  mkdir -p "$WEB_ROOT"
  if command -v rsync >/dev/null; then
    rsync -a --delete "$BUILD_DIR"/ "$WEB_ROOT"/
  else
    rm -rf "${WEB_ROOT:?}/"* && cp -a "$BUILD_DIR"/. "$WEB_ROOT"/
  fi
  printf '%s\n%s\n' "$UPSTREAM_COMMIT" "$UPSTREAM_DATE" > "$WEB_ROOT/upstream-commit.txt"
  if [ "$(id -u)" -eq 0 ] && [ -n "${WEB_USER:-}" ]; then
    chown -R "${WEB_USER}:${WEB_USER}" "$WEB_ROOT"
  fi
  log "Done — ${UPSTREAM_COMMIT} is live at ${APP_URL:-https://app.imap.li}"
else
  log "Build finished (--no-deploy): ${BUILD_DIR}"
fi
