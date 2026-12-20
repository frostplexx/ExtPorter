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
