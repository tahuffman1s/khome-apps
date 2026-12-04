#!/bin/sh
# Walk through the News app in khome's emulator, against a little website with feeds
# served from this machine. Needs a khome checkout with an emulator build
# (./kodev build):
#
#   KHOME=/path/to/khome sh tools/tests/news_emu.sh [outdir] [emu.sh options]
#
# Screenshots go to outdir (default /tmp/news-emu-out). Look at them.
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
KHOME="${KHOME:-$REPO/../khome}"
OUT="${1:-/tmp/news-emu-out}"
[ $# -gt 0 ] && shift
PORT="${NEWS_TEST_PORT:-8139}"
[ -f "$KHOME/tools/khome-tests/emu.sh" ] || { echo "No khome checkout at $KHOME (set KHOME)."; exit 1; }

python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$HERE/news_site" >/dev/null 2>&1 &
SERVER=$!
LIB="$(mktemp -d /tmp/news-emu-lib.XXXXXX)"
trap 'kill "$SERVER" 2>/dev/null; rm -rf "$LIB"' EXIT
sleep 1

sh "$KHOME/tools/khome-tests/emu.sh" -o "$OUT" "$@" \
    -e KHOME_APPS_DIR="$REPO/apps" \
    -e KHOME_LIBRARY_DIR="$LIB" \
    -e KHOME_EMU_HELPERS="$KHOME/tools/khome-tests/emu" \
    -e NEWS_TEST_SITE="http://127.0.0.1:$PORT" \
    "$HERE/news_emu.lua" "$LIB"
