#!/usr/bin/env bash
#
# End-to-end test of the self-contained setup.sh on a clean macOS Apple Silicon
# Tart VM. Verifies that setup works with only stock macOS tools (no Nix, Rust,
# Xcode CLT, Node, Docker or Python), keeps everything in one folder, is
# idempotent, and uninstalls cleanly.
#
# Requires: tart (provided by flake.nix devShell).
# Image:    ghcr.io/cirruslabs/macos-tahoe-base:latest (pulled by `tart clone`)
# Access:   `tart exec` via the pre-installed Tart Guest Agent (no SSH needed)
#
# Usage:
#   ./scripts/test_e2e_tart.sh [OPTIONS]
#
# Options:
#   --vm-name <name>   VM name to create (default: extporter-eval-test-<pid>)
#   --image <image>    Tart image (default: ghcr.io/cirruslabs/macos-tahoe-base:latest)
#   --tag <tag>        Release tag passed to setup.sh
#   --binary-url <url> Binary URL passed to setup.sh (for testing before release)
#   --binary-path <p>  Local analyzer binary copied into the guest and passed to setup.sh
#   --headless         Run the VM without opening a window (default: opens a Tart window)
#   --graphics         Compatibility flag (window is shown by default)
#   --keep-vm          Keep the VM after the test (for inspection/manual GUI run)
#   -h, --help         Show this help

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

VM_NAME="extporter-eval-test-$$"
IMAGE="ghcr.io/cirruslabs/macos-tahoe-base:latest"
SETUP_TAG=""
SETUP_BINARY_URL=""
SETUP_BINARY_PATH=""
GRAPHICS=1
KEEP_VM=0
IP=""
VM_PID=""

usage() {
    sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
    case "$1" in
        --vm-name) [ $# -ge 2 ] || { echo "--vm-name requires a value" >&2; exit 1; }; VM_NAME="$2"; shift 2 ;;
        --vm-name=*) VM_NAME="${1#*=}"; shift ;;
        --image) [ $# -ge 2 ] || { echo "--image requires a value" >&2; exit 1; }; IMAGE="$2"; shift 2 ;;
        --image=*) IMAGE="${1#*=}"; shift ;;
        --tag) [ $# -ge 2 ] || { echo "--tag requires a value" >&2; exit 1; }; SETUP_TAG="$2"; shift 2 ;;
        --tag=*) SETUP_TAG="${1#*=}"; shift ;;
        --binary-url) [ $# -ge 2 ] || { echo "--binary-url requires a value" >&2; exit 1; }; SETUP_BINARY_URL="$2"; shift 2 ;;
        --binary-url=*) SETUP_BINARY_URL="${1#*=}"; shift ;;
        --binary-path) [ $# -ge 2 ] || { echo "--binary-path requires a value" >&2; exit 1; }; SETUP_BINARY_PATH="$2"; shift 2 ;;
        --binary-path=*) SETUP_BINARY_PATH="${1#*=}"; shift ;;
        --graphics) GRAPHICS=1; shift ;;
        --headless) GRAPHICS=0; shift ;;
        --keep-vm) KEEP_VM=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1 (use --help)" >&2; exit 1 ;;
    esac
done

command -v tart >/dev/null 2>&1 || {
    echo "Error: required command not found: tart" >&2
    echo "Hint: enter the Nix dev shell (direnv allow / nix develop), which provides tart." >&2
    exit 1
}

if tart list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$VM_NAME"; then
    echo "Error: Tart VM '$VM_NAME' already exists. Choose another --vm-name or delete it with: tart delete $VM_NAME" >&2
    exit 1
fi

cleanup() {
    if [ "$KEEP_VM" -eq 1 ]; then
        echo "Keeping VM '$VM_NAME'${IP:+ (IP: $IP)}. Delete with: tart delete $VM_NAME"
        return
    fi
    echo "Cleaning up VM '$VM_NAME' ..."
    tart stop "$VM_NAME" >/dev/null 2>&1 || true
    if [ -n "$VM_PID" ]; then
        wait "$VM_PID" 2>/dev/null || true
    fi
    tart delete "$VM_NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

guest_script() {
    # Run a bash script from stdin inside the guest, forwarding any extra args.
    tart exec -i "$VM_NAME" /bin/bash -s -- "$@"
}

guest_copy() {
    # guest_copy <local-file> <guest-path>
    local src="$1"
    local dest="$2"
    tart exec -i "$VM_NAME" /bin/bash -c "cat > '$dest'" < "$src"
}

echo "Cloning Tart VM '$VM_NAME' from $IMAGE ..."
tart clone "$IMAGE" "$VM_NAME"

echo "Booting VM '$VM_NAME' ..."
if [ "$GRAPHICS" -eq 1 ]; then
    echo "Opening Tart VM window '$VM_NAME' (use --headless to suppress, --keep-vm to leave it open afterward) ..."
    tart run "$VM_NAME" >/dev/null 2>&1 &
else
    tart run --no-graphics "$VM_NAME" >/dev/null 2>&1 &
fi
VM_PID=$!

echo "Waiting for Tart Guest Agent ..."
AGENT_READY=0
for i in $(seq 1 90); do
    if tart exec "$VM_NAME" /usr/bin/true >/dev/null 2>&1; then
        AGENT_READY=1
        break
    fi
    sleep 2
done
[ "$AGENT_READY" -eq 1 ] || { echo "Error: Tart Guest Agent did not become ready" >&2; exit 1; }
IP="$(tart ip "$VM_NAME" 2>/dev/null || true)"
echo "Guest agent ready (IP: ${IP:-unknown})"

echo "Checking guest environment ..."
guest_script <<'EOF'
set -e
echo "macOS: $(/usr/bin/sw_vers -productVersion) ($(/usr/bin/uname -m))"
echo "User:  $(/usr/bin/whoami)"
for tool in nix cargo rustc node yarn docker; do
    if command -v "$tool" >/dev/null 2>&1; then
        echo "NOTE: $tool is already present in image; test verifies setup does not rely on it"
    fi
done
EOF

echo "Copying setup.sh into guest ..."
guest_copy "$PROJECT_ROOT/setup.sh" /Users/admin/setup.sh

SETUP_EXTRA_ARGS=""
if [ -n "$SETUP_TAG" ]; then
    SETUP_EXTRA_ARGS="$SETUP_EXTRA_ARGS --tag $(printf '%q' "$SETUP_TAG")"
fi
if [ -n "$SETUP_BINARY_URL" ]; then
    SETUP_EXTRA_ARGS="$SETUP_EXTRA_ARGS --binary-url $(printf '%q' "$SETUP_BINARY_URL")"
fi
if [ -n "$SETUP_BINARY_PATH" ]; then
    [ -f "$SETUP_BINARY_PATH" ] || { echo "Error: local binary not found: $SETUP_BINARY_PATH" >&2; exit 1; }
    echo "Copying local analyzer binary into guest ..."
    guest_copy "$SETUP_BINARY_PATH" /Users/admin/ext_analyzer_test
    SETUP_EXTRA_ARGS="$SETUP_EXTRA_ARGS --binary-path /Users/admin/ext_analyzer_test"
fi

echo "Running setup.sh inside VM ..."
# shellcheck disable=SC2086
tart exec "$VM_NAME" /bin/bash -c "chmod +x /Users/admin/setup.sh && /Users/admin/setup.sh --dir /Users/admin/ExtPorterEval $SETUP_EXTRA_ARGS"

echo "Verifying single-folder installation ..."
guest_script <<'EOF'
set -e
INSTALL=/Users/admin/ExtPorterEval
"$INSTALL/run.sh" --version
"$INSTALL/setup.sh" --check

for path in \
    "$INSTALL/bin/ext_analyzer" \
    "$INSTALL/config.env" \
    "$INSTALL/run.sh" \
    "$INSTALL/tunnel.sh" \
    "$INSTALL/uninstall.sh" \
    "$INSTALL/README.txt" \
    "$INSTALL/.extporter-eval" \
    "$INSTALL/chrome/mac_arm-130.0.6723.116/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing" \
    "$INSTALL/chrome/mac_arm-141.0.7390.123/chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"; do
    test -e "$path" || { echo "Missing expected path: $path" >&2; exit 1; }
done

# All artifacts should live under the single install folder
for unexpected in /Users/admin/.config/extporter /Users/admin/.extporter /usr/local/bin/ext_analyzer; do
    if [ -e "$unexpected" ]; then
        echo "Found unexpected file outside install folder: $unexpected" >&2
        exit 1
    fi
done
EOF

echo "Testing idempotent re-run preserves custom config ..."
# shellcheck disable=SC2086
guest_script $SETUP_EXTRA_ARGS <<'EOF'
set -e
INSTALL=/Users/admin/ExtPorterEval
cp "$INSTALL/config.env" /tmp/config.before
printf 'WS_URL=ws://localhost:9999\n' >> "$INSTALL/config.env"
/Users/admin/setup.sh --dir "$INSTALL" "$@" >/dev/null
grep -q '^WS_URL=ws://localhost:9999$' "$INSTALL/config.env"
cp /tmp/config.before "$INSTALL/config.env"
/Users/admin/ExtPorterEval/setup.sh --check >/dev/null
EOF

echo "Testing uninstall ..."
guest_script <<'EOF'
set -e
/Users/admin/ExtPorterEval/uninstall.sh --yes
test ! -e /Users/admin/ExtPorterEval || { echo "Install folder still exists after uninstall" >&2; exit 1; }
test ! -e /Users/admin/.config/extporter
EOF

echo "Tart E2E setup test passed."
