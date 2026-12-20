#!/usr/bin/env bash
#
# Export the ExtPorter MongoDB `reports` collection after an evaluation run.
# Optionally also exports a CSV using scripts/download_reports.py (requires
# python3 + pymongo on this machine and MongoDB reachable on localhost:27017).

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
CSV_PATH=""

usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Export the MongoDB '$COLLECTION' collection to a timestamped gzipped archive.

Options:
  --container <name>    MongoDB Docker container (default: $CONTAINER)
  --db <name>           Database name (default: $DB_NAME)
  --collection <name>   Collection name (default: $COLLECTION)
  --uri <uri>           Use mongodump directly with this MongoDB URI
  --backup-dir <dir>    Output directory (default: $BACKUP_DIR)
  --csv <path>          Also export CSV via scripts/download_reports.py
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
        --csv) [ $# -ge 2 ] || die "--csv requires a path"; CSV_PATH="$2"; shift 2 ;;
        --csv=*) CSV_PATH="${1#*=}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "Unknown option: $1 (use --help)" ;;
    esac
done

if [ -n "$URI" ]; then
    command -v mongodump >/dev/null 2>&1 || die "mongodump not found in PATH (needed with --uri)"
else
    command -v docker >/dev/null 2>&1 || die "docker not found in PATH (or pass --uri)"
    if [ "$CONTAINER" = "migrator-mongodb" ] && ! docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q '^true$'; then
        DETECTED_CONTAINER="$(docker ps --filter label=com.docker.compose.service=mongodb --format '{{.Names}}' 2>/dev/null | head -n 1)"
        if [ -n "$DETECTED_CONTAINER" ]; then
            CONTAINER="$DETECTED_CONTAINER"
        fi
    fi
    docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q '^true$' \
        || die "MongoDB container '$CONTAINER' is not running."
fi

mkdir -p "$BACKUP_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_FILE="$BACKUP_DIR/${COLLECTION}-export-${STAMP}.archive.gz"

log "Exporting $DB_NAME.$COLLECTION to $BACKUP_FILE ..."
if [ -n "$URI" ]; then
    mongodump --uri "$URI" --db "$DB_NAME" --collection "$COLLECTION" \
        --archive="$BACKUP_FILE" --gzip
else
    CONTAINER_TMP="/tmp/extporter_${COLLECTION}_export_$$.archive.gz"
    docker exec "$CONTAINER" mongodump --db "$DB_NAME" --collection "$COLLECTION" \
        --archive="$CONTAINER_TMP" --gzip \
        --username "$MONGO_USER" --password "$MONGO_PASSWORD" \
        --authenticationDatabase "$AUTH_DB" >/dev/null
    docker cp "$CONTAINER:$CONTAINER_TMP" "$BACKUP_FILE" >/dev/null
    docker exec "$CONTAINER" rm -f "$CONTAINER_TMP" >/dev/null
fi

[ -s "$BACKUP_FILE" ] || die "Export file is missing or empty: $BACKUP_FILE"
log "Exported: $BACKUP_FILE ($(wc -c < "$BACKUP_FILE" | tr -d ' ') bytes)"

if [ -n "$CSV_PATH" ]; then
    command -v python3 >/dev/null 2>&1 || die "python3 not found (needed for --csv)"
    CSV_URI="${URI:-mongodb://${MONGO_USER}:${MONGO_PASSWORD}@localhost:27017/${DB_NAME}?authSource=${AUTH_DB}}"
    log "Exporting CSV to $CSV_PATH ..."
    python3 "$PROJECT_ROOT/scripts/download_reports.py" "$CSV_PATH" --uri "$CSV_URI"
    log "CSV exported: $CSV_PATH"
fi
