#!/bin/sh
# Walk through the Weather app in khome's emulator, against a stand-in for the weather
# service served from this machine. Needs a khome checkout with an emulator build
# (./kodev build):
#
#   KHOME=/path/to/khome sh tools/tests/weather_emu.sh [outdir] [emu.sh options]
#
# Screenshots go to outdir (default /tmp/weather-emu-out). Look at them.
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
KHOME="${KHOME:-$REPO/../khome}"
OUT="${1:-/tmp/weather-emu-out}"
[ $# -gt 0 ] && shift
PORT="${WEATHER_TEST_PORT:-8138}"
[ -f "$KHOME/tools/khome-tests/emu.sh" ] || { echo "No khome checkout at $KHOME (set KHOME)."; exit 1; }

SITE="$(mktemp -d /tmp/weather-emu-site.XXXXXX)"
python3 "$HERE/weather_site.py" "$SITE" || exit 1
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$SITE" >/dev/null 2>&1 &
SERVER=$!
LIB="$(mktemp -d /tmp/weather-emu-lib.XXXXXX)"
trap 'kill "$SERVER" 2>/dev/null; rm -rf "$SITE" "$LIB"' EXIT
sleep 1

sh "$KHOME/tools/khome-tests/emu.sh" -o "$OUT" "$@" \
    -e KHOME_APPS_DIR="$REPO/apps" \
    -e KHOME_LIBRARY_DIR="$LIB" \
    -e KHOME_EMU_HELPERS="$KHOME/tools/khome-tests/emu" \
    -e KHOME_WEATHER_API="http://127.0.0.1:$PORT" \
    -e KHOME_WEATHER_GEO="http://127.0.0.1:$PORT" \
    "$HERE/weather_emu.lua" "$LIB"
