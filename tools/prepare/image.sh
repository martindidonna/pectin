#!/bin/bash
# Make a drive image instead of writing a drive, on a Mac or in a macOS virtual machine without USB drives.
set -euo pipefail
cd "$(dirname "$0")/../.."
if [[ "$(uname -s)" != Darwin || "$(sysctl -in sysctl.proc_translated)" == 1 ]]; then
    echo "Run this in macOS, in a native Terminal session." >&2; exit 1
fi
if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --find clang >/dev/null 2>&1; then
    echo "Install Apple's command line tools first: xcode-select --install" >&2; exit 1
fi
umask 077
export PECTIN_TOOLS=/opt/homebrew
if [[ "$(uname -m)" == x86_64 ]]; then
    export PECTIN_TOOLS="$PWD/build/host"
    /bin/bash tools/prepare/intel-host.sh "$PECTIN_TOOLS"
fi
export PATH="$PECTIN_TOOLS/bin:/usr/bin:/bin:/usr/sbin:/sbin"
exec /usr/bin/caffeinate -i "$PECTIN_TOOLS/bin/python3" -B tools/prepare/image.py "$@"
