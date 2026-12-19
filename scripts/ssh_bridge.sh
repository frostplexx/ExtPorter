#!/usr/bin/env bash
# Creates an SSH tunnel forwarding a remote ExtPorter WebSocket port to localhost.
#
# Usage: ./scripts/ssh_bridge.sh <user@remote-host> [local-port] [remote-port] [ssh-port] [extra ssh options...]
# Example: ./scripts/ssh_bridge.sh user@example.com 8080 8080 22

set -e

usage() {
    cat <<'EOF'
Usage: ./scripts/ssh_bridge.sh <user@remote-host> [local-port] [remote-port] [ssh-port] [extra ssh options...]

Examples:
  ./scripts/ssh_bridge.sh user@example.com
  ./scripts/ssh_bridge.sh user@example.com 8080 8080 22
  ./scripts/ssh_bridge.sh user@example.com 8080 8080 2222 -i ~/.ssh/mykey

Bridges remote port 8080 to local port 8080 so the analyzer can connect to
ws://localhost:8080. Extra arguments after the ssh port are passed to ssh.
EOF
}

if [ $# -lt 1 ]; then
    usage >&2
    exit 1
fi

REMOTE_HOST="$1"
shift

LOCAL_PORT="8080"
if [ $# -gt 0 ]; then LOCAL_PORT="$1"; shift; fi
REMOTE_PORT="8080"
if [ $# -gt 0 ]; then REMOTE_PORT="$1"; shift; fi
SSH_PORT="22"
if [ $# -gt 0 ]; then SSH_PORT="$1"; shift; fi

echo "Creating SSH tunnel..."
echo "Remote host: $REMOTE_HOST"
echo "SSH port: $SSH_PORT"
echo "Local forward: localhost:$LOCAL_PORT -> remote localhost:$REMOTE_PORT"
echo ""
echo "The analyzer can connect to: ws://localhost:$LOCAL_PORT"
echo "Press Ctrl+C to close the tunnel"
echo ""

exec ssh -N \
    -L "${LOCAL_PORT}:localhost:${REMOTE_PORT}" \
    -p "${SSH_PORT}" \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -o ExitOnForwardFailure=yes \
    "$@" "$REMOTE_HOST"
