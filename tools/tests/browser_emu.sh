#!/bin/sh
# Walk through the Browser app in khome's emulator, against a little website served
# from this machine. Needs a khome checkout with an emulator build (./kodev build):
#
#   KHOME=/path/to/khome sh tools/tests/browser_emu.sh [outdir] [emu.sh options]
#
# Screenshots go to outdir (default /tmp/browser-emu-out). Look at them.
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
KHOME="${KHOME:-$REPO/../khome}"
OUT="${1:-/tmp/browser-emu-out}"
[ $# -gt 0 ] && shift
PORT="${BROWSER_TEST_PORT:-8137}"
[ -f "$KHOME/tools/khome-tests/emu.sh" ] || { echo "No khome checkout at $KHOME (set KHOME)."; exit 1; }

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$HERE/browser_site" >/dev/null 2>&1 &
SERVER=$!
LIB="$(mktemp -d /tmp/browser-emu-lib.XXXXXX)"
trap 'kill "$SERVER" 2>/dev/null; rm -rf "$LIB"' EXIT
sleep 1

sh "$KHOME/tools/khome-tests/emu.sh" -o "$OUT" "$@" \
    -e KHOME_APPS_DIR="$REPO/apps" \
    -e KHOME_LIBRARY_DIR="$LIB" \
    -e KHOME_EMU_HELPERS="$KHOME/tools/khome-tests/emu" \
    -e BROWSER_TEST_SITE="http://127.0.0.1:$PORT" \
    "$HERE/browser_emu.lua" "$LIB"
