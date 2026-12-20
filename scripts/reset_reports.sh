#!/usr/bin/env bash
#
# Reset the ExtPorter testing state by clearing the MongoDB `reports` collection.
# Intended for server-side testing. Requires typing an explicit confirmation phrase:
#   Yes do as I say
#
# By default the current reports are backed up (mongodump) before clearing.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

CONTAINER="migrator-mongodb"
DB_NAME="migrator"
COLLECTION="reports"
MONGO_USER="admin"
MONGO_PASSWORD="password"
AUTH_DB="admin"
URI=""
BACKUP_DIR="$PROJECT_ROOT/backups"
DO_BACKUP=1
CONFIRM_PHRASE="Yes do as I say"

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Reset the ExtPorter server reports state for testing by clearing the
'$COLLECTION' collection. You must type the exact phrase:

    $CONFIRM_PHRASE

Options:
  --container <name>    MongoDB Docker container (default: $CONTAINER)
  --db <name>           Database name (default: $DB_NAME)
  --uri <uri>           Use mongodump/mongosh directly with this MongoDB URI
  --backup-dir <dir>    Backup directory before clearing (default: $BACKUP_DIR)
  --no-backup           Skip the automatic pre-reset backup
  -h, --help            Show this help
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
log() { printf '%s\n' "$*"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --container) [ $# -ge 2 ] || die "--container requires a name"; CONTAINER="$2"; shift 2 ;;
        --container=*) CONTAINER="${1#*=}"; shift ;;
        --db) [ $# -ge 2 ] || die "--db requires a name"; DB_NAME="$2"; shift 2 ;;
        --db=*) DB_NAME="${1#*=}"; shift ;;
        --uri) [ $# -ge 2 ] || die "--uri requires a URI"; URI="$2"; shift 2 ;;
        --uri=*) URI="${1#*=}"; shift ;;
        --backup-dir) [ $# -ge 2 ] || die "--backup-dir requires a path"; BACKUP_DIR="$2"; shift 2 ;;
        --backup-dir=*) BACKUP_DIR="${1#*=}"; shift ;;
        --no-backup) DO_BACKUP=0; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help)" ;;
    esac
done

if [ -n "$URI" ]; then
    command -v mongodump >/dev/null 2>&1 || [ "$DO_BACKUP" -eq 0 ] || die "mongodump not found in PATH (needed for backup; use --no-backup or --uri)"
    command -v mongosh >/dev/null 2>&1 || die "mongosh not found in PATH (needed with --uri)"
else
    command -v docker >/dev/null 2>&1 || die "docker not found in PATH (or pass --uri)"
    if [ "$CONTAINER" = "migrator-mongodb" ] && ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q '^true$'; then
        DETECTED_CONTAINER="$(docker ps --filter label=com.docker.compose.service=mongodb --format '{{.Names}}' 2>/dev/null | head -n 1)"
        if [ -n "$DETECTED_CONTAINER" ]; then
            CONTAINER="$DETECTED_CONTAINER"
        fi
    fi
    docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q '^true$' \
        || die "MongoDB container '$CONTAINER' is not running. Start it with ./scripts/docker-compose.sh up -d mongodb"
fi

count_collection() {
    local count
    if [ -n "$URI" ]; then
        count="$(mongosh "$URI" --quiet --eval "db.getCollection('${COLLECTION}').countDocuments({})")"
    else
        count="$(docker exec "$CONTAINER" mongosh --quiet \
            --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
            --authenticationDatabase "$AUTH_DB" "$DB_NAME" \
            --eval "db.getCollection('${COLLECTION}').countDocuments({})")"
    fi
    printf '%s' "$count" | tr -d '[:space:]'
}

BEFORE_COUNT="$(count_collection)"
[ -n "$BEFORE_COUNT" ] || die "Could not read document count for $DB_NAME.$COLLECTION"

log "ExtPorter report reset"
log "  Database:   $DB_NAME"
log "  Collection: $COLLECTION"
log "  Current documents: $BEFORE_COUNT"
log ""

printf 'This will delete ALL documents in %s.%s.\n' "$DB_NAME" "$COLLECTION"
printf 'Type exactly "%s" to continue: ' "$CONFIRM_PHRASE"
if ! read -r reply; then
    echo
    die "Aborted: no confirmation provided."
fi
if [ "$reply" != "$CONFIRM_PHRASE" ]; then
    echo "Aborted: confirmation did not match." >&2
    exit 1
fi

if [ "$DO_BACKUP" -eq 1 ]; then
    mkdir -p "$BACKUP_DIR"
    STAMP="$(date +%Y%m%d-%H%M%S)"
    BACKUP_FILE="$BACKUP_DIR/${COLLECTION}-pre-reset-${STAMP}.archive.gz"
    log "Backing up reports to $BACKUP_FILE ..."
    if [ -n "$URI" ]; then
        mongodump --uri "$URI" --db "$DB_NAME" --collection "$COLLECTION" \
            --archive="$BACKUP_FILE" --gzip
    else
        CONTAINER_TMP="/tmp/extporter_${COLLECTION}_reset_$$.archive.gz"
        docker exec "$CONTAINER" mongodump --db "$DB_NAME" --collection "$COLLECTION" \
            --archive="$CONTAINER_TMP" --gzip \
            --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
            --authenticationDatabase "$AUTH_DB" >/dev/null
        docker cp "$CONTAINER:$CONTAINER_TMP" "$BACKUP_FILE" >/dev/null
        docker exec "$CONTAINER" rm -f "$CONTAINER_TMP" >/dev/null
    fi
    [ -s "$BACKUP_FILE" ] || die "Backup file is missing or empty: $BACKUP_FILE"
    log "Backup complete: $BACKUP_FILE"
fi

if [ -n "$URI" ]; then
    mongosh "$URI" --quiet --eval "db.getCollection('${COLLECTION}').deleteMany({})" >/dev/null
else
    docker exec "$CONTAINER" mongosh --quiet \
        --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
        --authenticationDatabase "$AUTH_DB" "$DB_NAME" \
        --eval "db.getCollection('${COLLECTION}').deleteMany({})" >/dev/null
fi

AFTER_COUNT="$(count_collection)"
log "Reports cleared: $BEFORE_COUNT -> $AFTER_COUNT"
log "Reset complete."
