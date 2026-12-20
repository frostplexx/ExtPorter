#!/usr/bin/env bash
#
# Self-contained ExtPorter evaluation client installer for macOS Apple Silicon.
#
# This script downloads:
#   - the latest release binary of ext_analyzer (macOS arm64)
#   - pinned Chrome for Testing builds for MV2 and MV3 evaluation
# and writes config, launcher, tunnel and uninstall scripts into ONE folder
# (default: ~/ExtPorterEval). Uninstalling is deleting that folder.
#
# Works with the stock macOS bash 3.2 and built-in tools only. No Nix, Rust,
# Xcode Command Line Tools, Node, yarn, Docker, Python or jq required.

set -e

ORIGINAL_ARGS=("$@")

SETUP_VERSION=6

EXTPORTER_REPO="${EXTPORTER_REPO:-frostplexx/ExtPorter}"
DEFAULT_DIR="${EXTPORTER_EVAL_DIR:-$HOME/ExtPorterEval}"

INSTALL_DIR="$DEFAULT_DIR"
INSTALL_DIR_EXPLICIT=0
if [ -n "${EXTPORTER_EVAL_DIR:-}" ]; then
    INSTALL_DIR_EXPLICIT=1
fi
TAG=""
BINARY_URL=""
BINARY_PATH=""
FORCE=0
CHECK_ONLY=0
UNINSTALL=0
ASSUME_YES=0

CHROME_OLD_VERSION="130.0.6723.116"
CHROME_LATEST_VERSION="141.0.7390.123"
ASSET_NAME="ext_analyzer-macos-aarch64"

usage() {
    cat <<EOF
ExtPorter evaluation client setup (macOS Apple Silicon)

Usage: bash setup.sh [OPTIONS]

Options:
  --dir <path>          Install folder (default: \$HOME/ExtPorterEval)
  --tag <tag>           GitHub release tag to download (default: latest release)
  --binary-url <url>    Download the analyzer binary from this URL instead
  --binary-path <path>  Use a local analyzer binary instead of downloading
  --force               Re-download binary/Chrome and overwrite config
  --check               Verify an existing installation without downloading
  --uninstall           Uninstall the installation in the target folder
  -y, --yes             Do not ask for confirmation when uninstalling
  -h, --help            Show this help

Environment:
  EXTPORTER_EVAL_DIR    Default install folder
  EXTPORTER_REPO        GitHub repo (owner/name), default: $EXTPORTER_REPO
  GITHUB_TOKEN          Optional token for private-repo release downloads

Examples:
  bash setup.sh
  bash setup.sh --dir ~/ExtPorterEval
  bash setup.sh --binary-url https://example.com/ext_analyzer-macos-aarch64
EOF
}

log() {
    printf '%s\n' "$*"
}

die() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dir)
            [ $# -ge 2 ] || die "--dir requires a path"
            INSTALL_DIR="$2"
            INSTALL_DIR_EXPLICIT=1
            shift 2
            ;;
        --dir=*)
            INSTALL_DIR="${1#--dir=}"
            INSTALL_DIR_EXPLICIT=1
            shift
            ;;
        --tag|--version)
            [ $# -ge 2 ] || die "$1 requires a tag"
            TAG="$2"
            shift 2
            ;;
        --tag=*|--version=*)
            TAG="${1#*=}"
            shift
            ;;
        --binary-url)
            [ $# -ge 2 ] || die "--binary-url requires a URL"
            BINARY_URL="$2"
            shift 2
            ;;
        --binary-url=*)
            BINARY_URL="${1#--binary-url=}"
            shift
            ;;
        --binary-path)
            [ $# -ge 2 ] || die "--binary-path requires a path"
            BINARY_PATH="$2"
            shift 2
            ;;
        --binary-path=*)
            BINARY_PATH="${1#--binary-path=}"
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        --check)
            CHECK_ONLY=1
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -y|--yes)
            ASSUME_YES=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n\n' "$1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# If setup.sh is copied inside an existing install folder and no --dir was
# given, operate on that folder (so `<install>/setup.sh --check` works).
if [ "$INSTALL_DIR_EXPLICIT" -eq 0 ]; then
    SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
    if [ -n "$SELF_DIR" ] && [ -f "$SELF_DIR/.extporter-eval" ]; then
        INSTALL_DIR="$SELF_DIR"
    fi
fi

# Normalize install dir (expand leading ~ if passed after --dir=)
case "$INSTALL_DIR" in
    "~") INSTALL_DIR="$HOME" ;;
    "~/"*) INSTALL_DIR="$HOME/${INSTALL_DIR#~/}" ;;
esac
INSTALL_DIR="${INSTALL_DIR%/}"
[ -n "$INSTALL_DIR" ] || die "Install folder cannot be empty"
[ "$INSTALL_DIR" != "/" ] || die "Refusing to use / as install folder"

if [ "$UNINSTALL" -eq 1 ]; then
    if [ -x "$INSTALL_DIR/uninstall.sh" ]; then
        if [ "$ASSUME_YES" -eq 1 ]; then
            "$INSTALL_DIR/uninstall.sh" --yes
        else
            "$INSTALL_DIR/uninstall.sh"
        fi
        exit $?
    fi
    if [ -f "$INSTALL_DIR/.extporter-eval" ]; then
        if [ "$ASSUME_YES" -ne 1 ]; then
            printf 'Remove %s and everything in it? [y/N] ' "$INSTALL_DIR"
            read -r reply
            case "$reply" in
                y|Y|yes|YES) ;;
                *) log "Cancelled."; exit 0 ;;
            esac
        fi
        rm -rf "$INSTALL_DIR"
        log "Removed $INSTALL_DIR"
        exit 0
    fi
    die "No ExtPorter evaluation installation found at $INSTALL_DIR"
fi

OS_NAME="$(uname -s)"
ARCH_NAME="$(uname -m)"
if [ "$OS_NAME" != "Darwin" ]; then
    die "This setup is for macOS only (detected: $OS_NAME)."
fi
if [ "$ARCH_NAME" != "arm64" ]; then
    die "This setup requires Apple Silicon (arm64); detected: $ARCH_NAME."
fi

for cmd in curl unzip shasum chmod mktemp; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: $cmd"
done

TMP_DIR="$INSTALL_DIR/.downloads"
MARKER_FILE="$INSTALL_DIR/.extporter-eval"
BIN_PATH="$INSTALL_DIR/bin/ext_analyzer"
BIN_DIR="$INSTALL_DIR/bin"
CHROME_ROOT="$INSTALL_DIR/chrome"

chrome_dir_for_version() {
    printf '%s/mac_arm-%s' "$CHROME_ROOT" "$1"
}

chrome_exe_for_version() {
    printf '%s/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing' \
        "$(chrome_dir_for_version "$1")"
}

resolve_latest_tag() {
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        curl -fsSL \
            -H "Authorization: Bearer ${GITHUB_TOKEN}" \
            -H "Accept: application/vnd.github+json" \
            "https://api.github.com/repos/${EXTPORTER_REPO}/releases/latest" \
            | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
            | head -n 1
    else
        curl -fsSLI -o /dev/null -w '%{url_effective}' \
            "https://github.com/${EXTPORTER_REPO}/releases/latest" \
            | sed 's#.*/tag/##'
    fi
}

curl_fetch() {
    # curl_fetch <output> <url>
    local output="$1"
    local url="$2"
    if [ -n "${GITHUB_TOKEN:-}" ]; then
        curl -fsSL --retry 3 --connect-timeout 20 \
            -H "Authorization: Bearer ${GITHUB_TOKEN}" \
            -o "$output" "$url"
    else
        curl -fsSL --retry 3 --connect-timeout 20 -o "$output" "$url"
    fi
}

self_update_if_installed() {
    [ "${EXTPORTER_SELF_UPDATED:-0}" = "1" ] && return 0
    [ "${EXTPORTER_NO_SELF_UPDATE:-0}" = "1" ] && return 0
    local self_dir self_abs source_info
    source_info="${BASH_SOURCE[0]:-$0}"
    [ -n "$source_info" ] && [ -f "$source_info" ] || return 0
    self_dir="$(cd "$(dirname "$source_info")" 2>/dev/null && pwd || true)"
    [ -n "$self_dir" ] || return 0
    self_abs="$self_dir/$(basename "$source_info")"
    [ "$self_abs" = "$INSTALL_DIR/setup.sh" ] || return 0

    mkdir -p "$TMP_DIR" 2>/dev/null || return 0
    local tmp="$TMP_DIR/setup.sh.update.$$"
    local url="https://github.com/${EXTPORTER_REPO}/raw/refs/heads/main/setup.sh?t=$(date +%s)"
    if curl_fetch "$tmp" "$url" 2>/dev/null; then
        if [ "$(head -n 1 "$tmp" 2>/dev/null)" = "#!/usr/bin/env bash" ] \
            && grep -q "EXTPORTER_REPO" "$tmp" 2>/dev/null \
            && grep -q "self_update_if_installed" "$tmp" 2>/dev/null; then
            local current_ver remote_ver
            current_ver="$(sed -n 's/^SETUP_VERSION=//p' "$self_abs" | head -n 1)"
            remote_ver="$(sed -n 's/^SETUP_VERSION=//p' "$tmp" | head -n 1)"
            case "$current_ver" in ''|*[!0-9]*) current_ver=0 ;; esac
            case "$remote_ver" in ''|*[!0-9]*) remote_ver=0 ;; esac
            if [ "$remote_ver" -gt "$current_ver" ]; then
                chmod +x "$tmp"
                mv "$tmp" "$self_abs"
                log "Updated setup.sh from ${EXTPORTER_REPO} main (version ${current_ver} -> ${remote_ver}); restarting with the latest installer..."
                export EXTPORTER_SELF_UPDATED=1
                exec bash "$self_abs" "${ORIGINAL_ARGS[@]}"
            fi
        fi
    fi
    rm -f "$tmp"
}

self_update_if_installed

verify_binary() {
    [ -x "$BIN_PATH" ] || return 1
    "$BIN_PATH" --version >/dev/null 2>&1 || return 1
    return 0
}

verify_chrome() {
    local exe
    exe="$(chrome_exe_for_version "$1")"
    [ -x "$exe" ] || return 1
    "$exe" --version >/dev/null 2>&1 || return 1
    return 0
}

install_binary() {
    mkdir -p "$BIN_DIR" "$TMP_DIR"
    if [ "$CHECK_ONLY" -eq 1 ]; then
        return 0
    fi

    local tmp="$TMP_DIR/ext_analyzer.$$"
    local tmp_checksum="$TMP_DIR/ext_analyzer.sha256.$$"
    rm -f "$tmp" "$tmp_checksum"

    if [ -n "$BINARY_PATH" ]; then
        [ -f "$BINARY_PATH" ] || die "Local binary not found: $BINARY_PATH"
        log "Using local binary: $BINARY_PATH"
        cp "$BINARY_PATH" "$tmp"
    elif [ -n "$BINARY_URL" ]; then
        log "Downloading analyzer binary from $BINARY_URL ..."
        curl_fetch "$tmp" "$BINARY_URL" || die "Failed to download analyzer binary from $BINARY_URL"
    else
        if [ -z "$TAG" ]; then
            log "Resolving latest release tag for ${EXTPORTER_REPO} ..."
            TAG="$(resolve_latest_tag)"
            case "$TAG" in
                ""|http://*|https://*)
                    die "No GitHub release found for ${EXTPORTER_REPO} yet. Wait for the Build Client workflow to publish a release, or pass --tag, --binary-url or --binary-path."
                    ;;
            esac
            [ -n "$TAG" ] || die "Could not resolve latest GitHub release tag. Pass --tag, --binary-url or --binary-path."
        fi
        local asset_url="https://github.com/${EXTPORTER_REPO}/releases/download/${TAG}/${ASSET_NAME}"
        log "Downloading analyzer binary ${TAG}/${ASSET_NAME} ..."
        curl_fetch "$tmp" "$asset_url" || die "Failed to download analyzer binary: $asset_url"

        # Checksums are published alongside release assets. Require them for
        # default release downloads so we do not install a corrupted binary.
        log "Downloading checksum ..."
        curl_fetch "$tmp_checksum" "${asset_url}.sha256" \
            || die "Failed to download checksum ${asset_url}.sha256"
        local expected actual
        expected="$(awk '{print $1}' "$tmp_checksum" | head -n 1)"
        actual="$(shasum -a 256 "$tmp" | awk '{print $1}')"
        [ -n "$expected" ] || die "Checksum file was empty"
        [ "$expected" = "$actual" ] || die "Checksum mismatch for analyzer binary (expected $expected, got $actual)"
        log "Verified analyzer binary checksum"
    fi

    chmod +x "$tmp"
    if command -v xattr >/dev/null 2>&1; then
        xattr -dr com.apple.quarantine "$tmp" >/dev/null 2>&1 || true
    fi
    mv "$tmp" "$BIN_PATH"
    rm -f "$tmp_checksum"

    verify_binary || die "Downloaded analyzer binary failed to run with --version"
    log "Installed analyzer binary: $BIN_PATH"
}

install_chrome_version() {
    local version="$1"
    local dir exe zip
    dir="$(chrome_dir_for_version "$version")"
    exe="$(chrome_exe_for_version "$version")"
    zip="$TMP_DIR/chrome-${version}.zip"

    if [ "$CHECK_ONLY" -eq 1 ]; then
        return 0
    fi

    if [ "$FORCE" -eq 0 ] && [ -x "$exe" ]; then
        log "Chrome for Testing $version already installed"
        return 0
    fi

    log "Downloading Chrome for Testing $version (mac-arm64) ..."
    curl_fetch "$zip" "https://storage.googleapis.com/chrome-for-testing-public/${version}/mac-arm64/chrome-mac-arm64.zip" \
        || die "Failed to download Chrome for Testing $version"

    rm -rf "$dir"
    mkdir -p "$dir"
    unzip -q "$zip" -d "$dir" || die "Failed to unzip Chrome for Testing $version"
    rm -f "$zip"

    chmod +x "$exe" 2>/dev/null || true
    if command -v xattr >/dev/null 2>&1; then
        xattr -dr com.apple.quarantine "$dir" >/dev/null 2>&1 || true
    fi

    verify_chrome "$version" || die "Chrome for Testing $version did not verify (missing executable or --version failed): $exe"
    log "Installed Chrome for Testing $version: $exe"
}

write_config() {
    local cfg="$INSTALL_DIR/config.env"
    local old_line latest_line log_line

    old_line="CHROME_OLD=\"\$DIR/chrome/mac_arm-${CHROME_OLD_VERSION}/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing\""
    latest_line="CHROME_LATESTS=\"\$DIR/chrome/mac_arm-${CHROME_LATEST_VERSION}/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing\""
    log_line="EXT_ANALYZER_LOG=\"\$DIR/logs/ext_analyzer.log\""

    if [ -f "$cfg" ] && [ "$FORCE" -eq 0 ]; then
        grep -q '^WS_URL=' "$cfg" || printf 'WS_URL=ws://localhost:8080\n' >> "$cfg"
        grep -q '^CHROME_OLD=' "$cfg" || printf '%s\n' "$old_line" >> "$cfg"
        grep -q '^CHROME_LATESTS=' "$cfg" || printf '%s\n' "$latest_line" >> "$cfg"
        grep -q '^EXT_ANALYZER_LOG=' "$cfg" || printf '%s\n' "$log_line" >> "$cfg"
        log "Preserved existing config: $cfg"
    else
        cat > "$cfg" <<EOF
# ExtPorter evaluation client configuration
# Change WS_URL if your tunnel forwards to a different host/port.
WS_URL=ws://localhost:8080

# Chrome for Testing builds for MV2 (old) and MV3 (latest)
${old_line}
${latest_line}

# Analyzer log file (kept inside this folder)
${log_line}
EOF
        log "Wrote config: $cfg"
    fi
}

write_launchers() {
    local link="${1:-$INSTALL_DIR/setup.sh}"

    cat > "$INSTALL_DIR/run.sh" <<'EOF'
#!/usr/bin/env bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$DIR/config.env"

if [ ! -f "$CONFIG" ]; then
    echo "Missing config: $CONFIG (re-run setup.sh)" >&2
    exit 1
fi

if [ -f "$DIR/bin/ext_analyzer" ] && { [ "${1:-}" = "--version" ] || [ "${1:-}" = "-V" ] || [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; }; then
    exec "$DIR/bin/ext_analyzer" "$@"
fi

set -a
. "$CONFIG"
set +a

: "${WS_URL:=ws://localhost:8080}"

if [ ! -x "$DIR/bin/ext_analyzer" ]; then
    echo "Analyzer binary missing: $DIR/bin/ext_analyzer (re-run setup.sh)" >&2
    exit 1
fi

if [ -z "${CHROME_OLD:-}" ] || [ ! -x "$CHROME_OLD" ]; then
    echo "CHROME_OLD is missing or not executable: ${CHROME_OLD:-<unset>}" >&2
    echo "Re-run: $DIR/setup.sh --force" >&2
    exit 1
fi

if [ -z "${CHROME_LATESTS:-}" ] || [ ! -x "$CHROME_LATESTS" ]; then
    echo "CHROME_LATESTS is missing or not executable: ${CHROME_LATESTS:-<unset>}" >&2
    echo "Re-run: $DIR/setup.sh --force" >&2
    exit 1
fi

# Derive local host/port from WS_URL (e.g. ws://localhost:8080)
hostport="${WS_URL#*://}"
hostport="${hostport%%/*}"
host="${hostport%%:*}"
port="${hostport##*:}"
if [ "$port" = "$host" ] || [ -z "$port" ]; then
    port="8080"
fi

if command -v nc >/dev/null 2>&1; then
    if ! nc -z "$host" "$port" >/dev/null 2>&1; then
        echo "Warning: could not connect to $host:$port (is the SSH tunnel running?)" >&2
        echo "Hint: in another terminal run: $DIR/tunnel.sh <user>@<server-host> 8080 8080 22" >&2
    fi
fi

mkdir -p "$DIR/logs" "$DIR/tmp"
export TMPDIR="$DIR/tmp"
export EXT_ANALYZER_LOG="${EXT_ANALYZER_LOG:-$DIR/logs/ext_analyzer.log}"

cd "$DIR"
exec "$DIR/bin/ext_analyzer" "$@"
EOF

    cat > "$INSTALL_DIR/tunnel.sh" <<'EOF'
#!/usr/bin/env bash
set -e

usage() {
    cat <<'USAGE'
Usage: ./tunnel.sh <user@remote-host> [local-port] [remote-port] [ssh-port] [extra ssh options...]

Creates an SSH tunnel to the ExtPorter server, waits until the local port is
listening, and reports whether the remote service responds.
Defaults: local-port=8080, remote-port=8080, ssh-port from ~/.ssh/config (or 22).

Examples:
  ./tunnel.sh PLAI_Server
  ./tunnel.sh supervisor@192.168.1.50
  ./tunnel.sh supervisor@server 8080 8080 22
  ./tunnel.sh supervisor@server 8080 8080 2222 -i ~/.ssh/mykey
USAGE
}

if [ $# -lt 1 ]; then
    usage >&2
    exit 1
fi
case "$1" in
    -h|--help) usage; exit 0 ;;
esac

REMOTE_HOST="$1"
shift

LOCAL_PORT="8080"
if [ $# -gt 0 ]; then LOCAL_PORT="$1"; shift; fi
REMOTE_PORT="8080"
if [ $# -gt 0 ]; then REMOTE_PORT="$1"; shift; fi
SSH_PORT=""
if [ $# -gt 0 ]; then SSH_PORT="$1"; shift; fi

command -v ssh >/dev/null 2>&1 || { echo "Error: ssh not found in PATH" >&2; exit 1; }

if ! SSH_CONFIG="$(ssh -G "$REMOTE_HOST" 2>/dev/null)"; then
    echo "Error: could not resolve SSH configuration for '$REMOTE_HOST'." >&2
    exit 1
fi
SSH_USER="$(printf '%s\n' "$SSH_CONFIG" | awk '/^user / {print $2; exit}')"
SSH_HOSTNAME="$(printf '%s\n' "$SSH_CONFIG" | awk '/^hostname / {print $2; exit}')"
SSH_CONFIG_PORT="$(printf '%s\n' "$SSH_CONFIG" | awk '/^port / {print $2; exit}')"
if [ -n "$SSH_PORT" ]; then
    EFFECTIVE_SSH_PORT="$SSH_PORT"
else
    SSH_PORT="$SSH_CONFIG_PORT"
    EFFECTIVE_SSH_PORT="${SSH_PORT:-22}"
fi

echo "SSH target: ${SSH_USER:-?}@${SSH_HOSTNAME:-$REMOTE_HOST} (port ${EFFECTIVE_SSH_PORT})"

# Refuse to start if local port is already occupied
if command -v nc >/dev/null 2>&1; then
    if nc -z 127.0.0.1 "$LOCAL_PORT" >/dev/null 2>&1 || nc -z localhost "$LOCAL_PORT" >/dev/null 2>&1; then
        echo "Error: local port ${LOCAL_PORT} is already in use." >&2
        if command -v lsof >/dev/null 2>&1; then
            echo "Current listener:" >&2
            lsof -nP -iTCP:"${LOCAL_PORT}" -sTCP:LISTEN 2>/dev/null | head -5 >&2 || true
        fi
        echo "Stop the existing process or choose a different local port." >&2
        exit 1
    fi
fi

CONTROL_PATH="/tmp/extporter-tunnel-${UID:-$(id -u)}-$$.sock"
rm -f "$CONTROL_PATH"

cleanup() {
    if [ -S "$CONTROL_PATH" ]; then
        echo ""
        echo "Closing SSH tunnel..."
        ssh -S "$CONTROL_PATH" -O exit "$REMOTE_HOST" >/dev/null 2>&1 || true
    fi
    rm -f "$CONTROL_PATH"
}
on_signal() {
    trap - INT TERM
    cleanup
    exit 130
}
trap on_signal INT TERM
trap cleanup EXIT

echo "Opening SSH tunnel:"
echo "  Local:  ws://localhost:${LOCAL_PORT} (127.0.0.1:${LOCAL_PORT})"
echo "  Remote: localhost:${REMOTE_PORT} via ${REMOTE_HOST}"
echo "  Press Ctrl+C in this terminal to close the tunnel."
echo ""

SSH_ARGS=(-N -f -M -S "$CONTROL_PATH" -L "${LOCAL_PORT}:localhost:${REMOTE_PORT}" \
    -o ConnectTimeout=15 \
    -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    -o ControlPersist=no)
if [ -n "$SSH_PORT" ]; then
    SSH_ARGS+=(-p "$SSH_PORT")
fi

if ! ssh "${SSH_ARGS[@]}" "$@" "$REMOTE_HOST"; then
    echo "" >&2
    echo "Error: SSH tunnel failed to start." >&2
    echo "Check that '${REMOTE_HOST}' is reachable, SSH auth works (try: ssh ${REMOTE_HOST}), and the SSH port is correct." >&2
    exit 1
fi

READY=0
for i in $(seq 1 15); do
    if command -v nc >/dev/null 2>&1; then
        if nc -z 127.0.0.1 "$LOCAL_PORT" >/dev/null 2>&1 || nc -z localhost "$LOCAL_PORT" >/dev/null 2>&1; then
            READY=1
            break
        fi
    else
        if (exec 3<>/dev/tcp/127.0.0.1/"$LOCAL_PORT") 2>/dev/null; then
            READY=1
            break
        fi
    fi
    sleep 1
done

if [ "$READY" -ne 1 ]; then
    echo "Error: SSH connected, but local port ${LOCAL_PORT} did not start listening." >&2
    cleanup
    exit 1
fi

echo "✓ Tunnel is up: localhost:${LOCAL_PORT} -> ${REMOTE_HOST}:localhost:${REMOTE_PORT}"
if command -v curl >/dev/null 2>&1; then
    HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:${LOCAL_PORT}/" 2>/dev/null || true)"
    case "$HTTP_CODE" in
        000|"")
            echo "  Note: tunnel is listening, but the remote service did not respond to an HTTP probe."
            echo "        Make sure the ExtPorter server is running on ${REMOTE_HOST} port ${REMOTE_PORT}."
            ;;
        *)
            echo "  Remote service responded to probe (HTTP ${HTTP_CODE})."
            ;;
    esac
fi
echo "  In another terminal run the analyzer."
echo "  Press Ctrl+C here to close the tunnel."

while ssh -S "$CONTROL_PATH" -O check "$REMOTE_HOST" >/dev/null 2>&1; do
    sleep 5
done
echo ""
echo "Tunnel closed."
EOF

    cat > "$INSTALL_DIR/reset-reports.sh" <<'EOF'
#!/usr/bin/env bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="$DIR/config.env"
[ -f "$CONFIG" ] || { echo "Missing config: $CONFIG (re-run setup.sh)" >&2; exit 1; }

set -a
. "$CONFIG"
set +a

if [ ! -x "$DIR/bin/ext_analyzer" ]; then
    echo "Analyzer binary missing: $DIR/bin/ext_analyzer (re-run setup.sh)" >&2
    exit 1
fi
if ! "$DIR/bin/ext_analyzer" --help 2>/dev/null | grep -q -- "--reset-reports"; then
    echo "Installed analyzer binary does not support --reset-reports. Re-run setup.sh to update it." >&2
    exit 1
fi

mkdir -p "$DIR/logs" "$DIR/tmp"
export TMPDIR="$DIR/tmp"
export EXT_ANALYZER_LOG="${EXT_ANALYZER_LOG:-$DIR/logs/ext_analyzer.log}"
cd "$DIR"
exec "$DIR/bin/ext_analyzer" --reset-reports "$@"
EOF

    cat > "$INSTALL_DIR/uninstall.sh" <<'EOF'
#!/usr/bin/env bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ ! -f "$DIR/.extporter-eval" ]; then
    echo "Refusing to uninstall: $DIR is not an ExtPorter evaluation folder (marker missing)." >&2
    exit 1
fi

if [ -z "$DIR" ] || [ "$DIR" = "/" ] || [ "$DIR" = "$HOME" ]; then
    echo "Refusing to remove unsafe path: $DIR" >&2
    exit 1
fi

ASSUME_YES=0
if [ "${1:-}" = "--yes" ] || [ "${1:-}" = "-y" ]; then
    ASSUME_YES=1
fi

if [ "$ASSUME_YES" -ne 1 ]; then
    printf 'Remove %s and everything inside it? [y/N] ' "$DIR"
    read -r reply
    case "$reply" in
        y|Y|yes|YES) ;;
        *) echo "Cancelled."; exit 0 ;;
    esac
fi

cd /
rm -rf "$DIR"
echo "Removed ExtPorter evaluation folder: $DIR"
EOF

    cat > "$INSTALL_DIR/README.txt" <<'EOF'
ExtPorter Evaluation Client
===========================

Everything for this installation lives in this folder. Uninstalling is just
deleting this folder (or running ./uninstall.sh).

1) Connect to the ExtPorter server (SSH tunnel)

   Open a terminal in this folder and run:

       ./tunnel.sh <user>@<server-host> 8080 8080 22

   Keep this terminal open. The client connects to ws://localhost:8080 by
   default. If needed, edit config.env and change WS_URL.

2) Run the analyzer

   In a second terminal, in this folder:

       ./run.sh

   If the tunnel is not running, run.sh prints a warning with a hint. You need
   a macOS desktop/GUI session because the analyzer launches Chrome windows.

3) Evaluation workflow (keyboard shortcuts)

   Tabs: 1 Migrator, 2 Explorer, 3 Analyzer, 4 Reports; Left/Right arrows switch.

   Explorer:
     /            search/filter
     Up/Down      navigate
     Enter/Esc    leave search
     a            open selected extension in Analyzer
     s            cycle sort order
     r            refresh list
     c            clear search

   Analyzer (normal mode):
     Enter        download extension, launch MV2 + MV3 Chrome, show report form
     o            download and launch browsers without report form
     q            close both browsers
     n            next untested extension
     b            previous untested extension
     k            open MV2/MV3 folders (kitty if available, otherwise Finder)
     d            toggle LLM description / Chrome Web Store description
     f            trigger LLM fix for current extension
     j / Down     scroll listeners panel down
     Up           scroll listeners panel up

   Report form:
     Tab / Shift+Tab  next / previous field
     Space            toggle value or cycle status
     y / n / u        mark focused listener working / not working / untested
     s                quick submit
     Enter            submit (on Submit) or move to next field
     Esc              cancel and close browsers
     Type in Notes field to enter notes

   LLM features are enabled on the ExtPorter server. The client automatically
   requests generated descriptions; the supervisor does not need GitHub auth.
   If descriptions fail, ask the server owner to check server-side LLM auth.

4) Resetting server reports (for testing)

   WARNING: This permanently deletes ALL testing reports on the server.
   The tunnel must be running.

       ./reset-reports.sh

   You must type the exact phrase "Yes do as I say" when prompted. The reset
   goes through the ExtPorter server; extensions are not modified. For a
   server-side backup before clearing, use scripts/reset_reports.sh on the
   server machine.

5) Where things are

   config.env       editable client configuration (WS_URL, Chrome paths)
   logs/            analyzer log (logs/ext_analyzer.log)
   tmp/             temporary Chrome profiles / extracted extensions
   bin/             analyzer binary
   chrome/          Chrome for Testing builds
   setup.sh         copy of installer for updates

6) Update / repair

   Re-run setup.sh (or ./setup.sh) to update binary/Chrome while preserving
   your config.env. Use ./setup.sh --force to reset config and redownload
   everything. Use ./setup.sh --check to verify the installation.

7) Uninstall

       ./uninstall.sh

   or simply delete this folder.

Troubleshooting:
- "CHROME_OLD ... not executable": re-run ./setup.sh --force.
- Cannot launch browsers: make sure you run ./run.sh from a GUI macOS session,
  and that macOS did not quarantine the downloaded Chrome apps.
- "could not connect": make sure tunnel.sh is still running, and check the
  server is running on the remote machine.
- Images unavailable: your terminal lacks graphics support; a placeholder is
  shown. All evaluation/reporting still works.
- Kitty is optional. Pressing k opens folders in Finder when kitty is missing.
EOF

    chmod +x "$INSTALL_DIR/run.sh" "$INSTALL_DIR/tunnel.sh" "$INSTALL_DIR/reset-reports.sh" "$INSTALL_DIR/uninstall.sh"

    if [ -n "$link" ] && [ -f "$link" ]; then
        local dest="$INSTALL_DIR/setup.sh"
        local src_abs
        src_abs="$(cd "$(dirname "$link")" && pwd)/$(basename "$link")"
        if [ "$src_abs" != "$dest" ]; then
            cp "$link" "$dest"
            chmod +x "$dest"
        fi
    fi

    log "Updated scripts: run.sh, tunnel.sh, reset-reports.sh, uninstall.sh, README.txt, setup.sh"
}

check_installation() {
    local failures=0

    if [ ! -x "$BIN_PATH" ]; then
        echo "FAIL: binary missing or not executable: $BIN_PATH" >&2
        failures=$((failures + 1))
    else
        if verify_binary; then
            echo "OK: $("$BIN_PATH" --version)"
        else
            echo "FAIL: binary --version failed: $BIN_PATH" >&2
            failures=$((failures + 1))
        fi
    fi

    local version exe version_output
    for version in "$CHROME_OLD_VERSION" "$CHROME_LATEST_VERSION"; do
        exe="$(chrome_exe_for_version "$version")"
        if [ ! -x "$exe" ]; then
            echo "FAIL: Chrome $version missing or not executable: $exe" >&2
            failures=$((failures + 1))
        else
            version_output="$("$exe" --version 2>&1 || true)"
            if [ -n "$version_output" ]; then
                echo "OK: $version_output"
            else
                echo "FAIL: Chrome $version --version produced no output: $exe" >&2
                failures=$((failures + 1))
            fi
        fi
    done

    local file
    for file in config.env run.sh tunnel.sh reset-reports.sh uninstall.sh README.txt .extporter-eval; do
        if [ ! -e "$INSTALL_DIR/$file" ]; then
            echo "FAIL: missing required file: $INSTALL_DIR/$file" >&2
            failures=$((failures + 1))
        fi
    done

    if [ "$failures" -eq 0 ]; then
        log "Installation check passed: $INSTALL_DIR"
        return 0
    fi
    return 1
}

if [ "$CHECK_ONLY" -eq 1 ]; then
    check_installation
    exit $?
fi

# Create the install folder and marker first so everything stays contained.
mkdir -p "$INSTALL_DIR" "$BIN_DIR" "$CHROME_ROOT" "$INSTALL_DIR/logs" "$INSTALL_DIR/tmp"
touch "$MARKER_FILE"

install_binary
install_chrome_version "$CHROME_OLD_VERSION"
install_chrome_version "$CHROME_LATEST_VERSION"
write_config
write_launchers "${BASH_SOURCE[0]:-}"

# Clean temporary download area
rm -rf "$TMP_DIR"

printf '\n'
log "ExtPorter evaluation client installed in: $INSTALL_DIR"
log ""
log "Next steps:"
log "  1. Start the SSH tunnel:"
log "       $INSTALL_DIR/tunnel.sh <user>@<server-host> 8080 8080 22"
log "  2. Run the analyzer in another terminal:"
log "       $INSTALL_DIR/run.sh"
log ""
log "Everything is contained in $INSTALL_DIR. Uninstall with:"
log "       $INSTALL_DIR/uninstall.sh"
