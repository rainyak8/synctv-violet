#!/bin/sh
# Run from the isolated Violet root. Refuse to overwrite earlier evidence.
set -eu
[ "$#" = 3 ] || { echo "Usage: $0 FIXTURE_DIRECTORY PINNED_VIOLET_JS NEW_OUTPUT_DIRECTORY" >&2; exit 2; }
umask 077
out=$3
mkdir "$out"
node tool/mkv/fixture-server.mjs "$1" "$2" > "$out/address" 2> "$out/server.log" &
pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT
trap 'exit 1' HUP INT TERM
n=0
while [ ! -s "$out/address" ]; do
    kill -0 "$pid" || { cat "$out/server.log" >&2; exit 1; }
    n=$((n+1))
    [ "$n" -lt 100 ] || exit 1
    sleep 0.1
done
node tool/mkv/browser.mjs "$(cat "$out/address")" "$out" > "$out/browser.json" 2> "$out/browser.log"
