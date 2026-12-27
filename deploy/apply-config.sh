#!/usr/bin/env bash
#
# Rewrite the deployment-specific constants of an upstream Nmail checkout.
#
#   apply-config.sh --config config.env --src /opt/nmail/src
#
# Upstream hardcodes the author's infrastructure (relay.nmail.li,
# blossom.nmail.li, app.nostrmail.org, uid.ovh, ...). This script replaces
# those literals with the values from config.env. It is meant to run on a
# clean checkout (after `git reset --hard origin/main`) and fails loudly when
# an expected literal is gone, so an upstream refactor is noticed at build
# time instead of silently shipping the wrong servers.
#
set -euo pipefail

CONFIG_FILE=""
SRC_DIR=""

while [ $# -gt 0 ]; do
  case "$1" in
    --config) CONFIG_FILE="$2"; shift 2 ;;
    --src) SRC_DIR="$2"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -n "$CONFIG_FILE" ] && [ -n "$SRC_DIR" ] || { echo "usage: $0 --config <env> --src <checkout>" >&2; exit 2; }
[ -f "$CONFIG_FILE" ] || { echo "config not found: $CONFIG_FILE" >&2; exit 1; }
[ -d "$SRC_DIR" ] || { echo "checkout not found: $SRC_DIR" >&2; exit 1; }

# config.env also defines the build/deploy paths (SRC_DIR, WEB_ROOT, ...), so
# keep the command line values aside and restore them after sourcing.
CLI_SRC_DIR="$SRC_DIR"
CLI_CONFIG_FILE="$CONFIG_FILE"
# shellcheck source=/dev/null
set -a; . "$CONFIG_FILE"; set +a
SRC_DIR="${CLI_SRC_DIR:-${SRC_DIR:-}}"
CONFIG_FILE="$CLI_CONFIG_FILE"

: "${APP_URL:?APP_URL is required in $CONFIG_FILE}"
: "${MAIL_DOMAIN:?MAIL_DOMAIN is required in $CONFIG_FILE}"
: "${RELAY:?RELAY is required in $CONFIG_FILE}"
: "${PRIVATE_RELAY:?PRIVATE_RELAY is required in $CONFIG_FILE}"
: "${BLOSSOM:?BLOSSOM is required in $CONFIG_FILE}"
: "${BLOSSOM_INBOX:?BLOSSOM_INBOX is required in $CONFIG_FILE}"
: "${PUSH_ENDPOINT:?PUSH_ENDPOINT is required in $CONFIG_FILE}"
: "${BRIDGES:?BRIDGES is required in $CONFIG_FILE}"

APP_URL="${APP_URL%/}"
NOSTR_CONFIG="$SRC_DIR/packages/nmail_core/lib/config/nostr_config.dart"
APP_CONFIG="$SRC_DIR/packages/nmail_core/lib/app/config/app_config.dart"
PUSH_SERVICE="$SRC_DIR/packages/nmail_core/lib/services/push_registration_service.dart"
WEB_DIR="$SRC_DIR/apps/nmail_standard/web"
LIB_DIR="$SRC_DIR/apps/nmail_standard/lib"

for f in "$NOSTR_CONFIG" "$APP_CONFIG" "$PUSH_SERVICE"; do
  [ -f "$f" ] || { echo "missing file in checkout: $f" >&2; exit 1; }
done

say() { printf '  %s\n' "$*"; }
die() { printf '\napply-config: FAILED\n  %s\n' "$*" >&2; exit 1; }

# Replace every literal occurrence of $2 in $1 with $3; fail if $2 is missing.
replace_literal() {
  local file="$1" old="$2" new="$3" min="${4:-1}" count
  count=$(grep -oF -- "$old" "$file" | wc -l | tr -d ' ')
  if [ "$count" -lt "$min" ]; then
    die "$(basename "$file"): expected >= $min occurrence(s) of '$old', found $count — upstream changed, update deploy/apply-config.sh"
  fi
  awk -v old="$old" -v new="$new" '
    {
      line = $0; out = ""
      while ((i = index(line, old)) > 0) {
        out = out substr(line, 1, i - 1) new
        line = substr(line, i + length(old))
      }
      print out line
    }' "$file" > "$file.applytmp"
  cat "$file.applytmp" > "$file"
  rm -f "$file.applytmp"
  say "$(basename "$file"): '${old}' -> '${new}' x${count}"
}

# Single-line ERE replacement; fail if the pattern is missing.
replace_regex() {
  local file="$1" pattern="$2" replacement="$3"
  grep -qE -- "$pattern" "$file" \
    || die "$(basename "$file"): pattern not found: $pattern — upstream changed, update deploy/apply-config.sh"
  sed -i -E "s|${pattern}|${replacement}|g" "$file"
}

echo "Applying $MAIL_DOMAIN config from $CONFIG_FILE"

# --- nostr_config.dart ------------------------------------------------------
replace_literal "$NOSTR_CONFIG" "wss://relay.nmail.li" "$RELAY" 4
replace_literal "$NOSTR_CONFIG" "wss://private.nmail.li" "$PRIVATE_RELAY"
# The inbox blossom literal has to go first, "blossom.nmail.li" is not a
# substring of it (quotes), but keep the order explicit anyway.
replace_literal "$NOSTR_CONFIG" "'https://blossom-inbox.nmail.li'" "'$BLOSSOM_INBOX'"
replace_literal "$NOSTR_CONFIG" "'https://blossom.nmail.li'" "'$BLOSSOM'"
replace_literal "$NOSTR_CONFIG" "https://app.nostrmail.org" "$APP_URL"

# recommendedBridges = ['a', 'b'];
bridges_literal=""
IFS=',' read -r -a bridge_arr <<< "$BRIDGES"
for b in "${bridge_arr[@]}"; do
  b="$(printf '%s' "$b" | tr -d '[:space:]')"
  [ -n "$b" ] || continue
  bridges_literal="${bridges_literal:+$bridges_literal, }'${b}'"
done
[ -n "$bridges_literal" ] || die "BRIDGES must list at least one domain"
replace_regex "$NOSTR_CONFIG" \
  "static const recommendedBridges = \[[^]]*\];" \
  "static const recommendedBridges = [${bridges_literal}];"
say "nostr_config.dart: recommendedBridges = [${bridges_literal}]"

# scheduler DVM pubkey (declaration spans two lines)
SCHEDULER_DVM="${SCHEDULER_DVM:-}"
if [ -n "$SCHEDULER_DVM" ]; then
  [[ "$SCHEDULER_DVM" =~ ^[0-9a-fA-F]{64}$ ]] || die "SCHEDULER_DVM must be 64 hex chars"
  current_dvm=$(grep -A1 -E "^[[:space:]]*static const schedulerDvm" "$NOSTR_CONFIG" \
    | tail -n 1 | sed -E "s/.*'([0-9a-fA-F]{64})'.*/\1/")
  [[ "$current_dvm" =~ ^[0-9a-fA-F]{64}$ ]] \
    || die "nostr_config.dart: could not read schedulerDvm pubkey — upstream changed"
  sed -i "s|${current_dvm}|${SCHEDULER_DVM,,}|g" "$NOSTR_CONFIG"
  say "nostr_config.dart: schedulerDvm -> ${SCHEDULER_DVM,,}"
else
  say "nostr_config.dart: schedulerDvm (upstream default kept)"
fi

# --- app_config.dart ------------------------------------------------------
replace_literal "$APP_CONFIG" "https://app.nostrmail.org" "$APP_URL"

# --- push_registration_service.dart --------------------------------------
replace_literal "$PUSH_SERVICE" "https://api.nmail.li/push/subscriptions" "$PUSH_ENDPOINT"

# --- web/CNAME ------------------------------------------------------------
HOST="${APP_URL#*://}"; HOST="${HOST%%/*}"
if [ -f "$WEB_DIR/CNAME" ]; then
  printf '%s\n' "$HOST" > "$WEB_DIR/CNAME"
  say "web/CNAME: $HOST"
fi

# --- firebase_options.dart ------------------------------------------------
FIREBASE_OPTIONS_B64="${FIREBASE_OPTIONS_B64:-}"
FIREBASE_OPTIONS_FILE="${FIREBASE_OPTIONS_FILE:-}"
if [ -n "$FIREBASE_OPTIONS_B64" ]; then
  printf '%s' "$FIREBASE_OPTIONS_B64" | base64 -d > "$LIB_DIR/firebase_options.dart"
  say "firebase_options.dart: from FIREBASE_OPTIONS_B64 (Web Push on)"
elif [ -n "$FIREBASE_OPTIONS_FILE" ]; then
  [ -f "$FIREBASE_OPTIONS_FILE" ] || die "FIREBASE_OPTIONS_FILE not found: $FIREBASE_OPTIONS_FILE"
  cp -- "$FIREBASE_OPTIONS_FILE" "$LIB_DIR/firebase_options.dart"
  say "firebase_options.dart: from $FIREBASE_OPTIONS_FILE (Web Push on)"
else
  cat > "$LIB_DIR/firebase_options.dart" <<'DART'
// GENERATED by deploy/apply-config.sh — this deployment has no Firebase
// project, so Web Push is off. FcmPush.init() throws, bootstrap.dart catches
// it, and the app starts normally without push notifications.
import 'package:firebase_core/firebase_core.dart' show FirebaseOptions;

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform => throw UnsupportedError(
        'Push notifications are not configured for this deployment.',
      );
}
DART
  say "firebase_options.dart: stub (Web Push off)"
fi

# --- leftovers ------------------------------------------------------------
leftovers=""
for f in "$NOSTR_CONFIG" "$APP_CONFIG" "$PUSH_SERVICE"; do
  found=$(grep -n -E "nmail\.li|nostrmail\.org" "$f" || true)
  [ -n "$found" ] && leftovers="${leftovers}${found}"$'\n'
done
if [ -n "$leftovers" ]; then
  printf '\napply-config: WARNING — author infrastructure still referenced:\n%s\n' "$leftovers"
fi

printf '\napply-config: ok for %s (%s)\n' "$MAIL_DOMAIN" "$APP_URL"
