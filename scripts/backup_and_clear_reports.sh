#!/usr/bin/env bash
#
# Safely back up the ExtPorter MongoDB `reports` collection and then clear it.
# The backup is written to a timestamped gzipped mongodump archive first and
# must be non-empty before anything is deleted. Other collections are untouched.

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
ASSUME_YES=0

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Back up the MongoDB '$COLLECTION' collection, verify the backup, then clear it.

Options:
  --container <name>    MongoDB Docker container (default: $CONTAINER)
  --db <name>           Database name (default: $DB_NAME)
  --collection <name>   Collection to back up/clear (default: $COLLECTION)
  --uri <uri>           Use mongodump/mongosh directly with this MongoDB URI
  --backup-dir <dir>    Backup directory (default: $BACKUP_DIR)
  -y, --yes             Skip confirmation before clearing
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
        --collection) [ $# -ge 2 ] || die "--collection requires a name"; COLLECTION="$2"; shift 2 ;;
        --collection=*) COLLECTION="${1#*=}"; shift ;;
        --uri) [ $# -ge 2 ] || die "--uri requires a URI"; URI="$2"; shift 2 ;;
        --uri=*) URI="${1#*=}"; shift ;;
        --backup-dir) [ $# -ge 2 ] || die "--backup-dir requires a path"; BACKUP_DIR="$2"; shift 2 ;;
        --backup-dir=*) BACKUP_DIR="${1#*=}"; shift ;;
        -y|--yes) ASSUME_YES=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help)" ;;
    esac
done

if [ -n "$URI" ]; then
    command -v mongodump >/dev/null 2>&1 || die "mongodump not found in PATH (needed with --uri)"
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

mkdir -p "$BACKUP_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_FILE="$BACKUP_DIR/${COLLECTION}-${STAMP}.archive.gz"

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

clear_collection() {
    if [ -n "$URI" ]; then
        mongosh "$URI" --quiet --eval "db.getCollection('${COLLECTION}').deleteMany({})" >/dev/null
    else
        docker exec "$CONTAINER" mongosh --quiet \
            --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
            --authenticationDatabase "$AUTH_DB" "$DB_NAME" \
            --eval "db.getCollection('${COLLECTION}').deleteMany({})" >/dev/null
    fi
}

BEFORE_COUNT="$(count_collection)"
[ -n "$BEFORE_COUNT" ] || die "Could not read document count for $DB_NAME.$COLLECTION"
log "Database: $DB_NAME | Collection: $COLLECTION"
log "Documents before backup: $BEFORE_COUNT"

log "Backing up to $BACKUP_FILE ..."
if [ -n "$URI" ]; then
    mongodump --uri "$URI" --db "$DB_NAME" --collection "$COLLECTION" \
        --archive="$BACKUP_FILE" --gzip
else
    CONTAINER_TMP="/tmp/extporter_${COLLECTION}_backup_$$.archive.gz"
    docker exec "$CONTAINER" mongodump --db "$DB_NAME" --collection "$COLLECTION" \
        --archive="$CONTAINER_TMP" --gzip \
        --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
        --authenticationDatabase "$AUTH_DB" >/dev/null
    docker cp "$CONTAINER:$CONTAINER_TMP" "$BACKUP_FILE" >/dev/null
    docker exec "$CONTAINER" rm -f "$CONTAINER_TMP" >/dev/null
fi

[ -s "$BACKUP_FILE" ] || die "Backup file is missing or empty: $BACKUP_FILE"
log "Backup complete: $BACKUP_FILE ($(wc -c < "$BACKUP_FILE" | tr -d ' ') bytes)"

if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'Clear %s.%s on %s? Existing documents are backed up. [y/N] ' "$DB_NAME" "$COLLECTION" "${URI:-$CONTAINER}"
    read -r reply
    case "$reply" in
        y|Y|yes|YES) ;;
        *) log "Cancelled. Backup kept at $BACKUP_FILE"; exit 0 ;;
    esac
fi

clear_collection
AFTER_COUNT="$(count_collection)"
log "Documents after clear: $AFTER_COUNT"
log "Done. Restore with: mongorestore --archive=$BACKUP_FILE --gzip --drop"
