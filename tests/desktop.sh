#!/usr/bin/env bash
set -euo pipefail

# Run in the flake's isolated X server and build directory.
readonly paperi="$1"
mkdir desktop-smoke
cd desktop-smoke
printf '# Carta\r\n\r\n*Minha carta* \xc3\xa9 curta.' >original
cp original carta.md
"$paperi" carta.md &
readonly pid=$!
trap 'kill "$pid" 2>/dev/null || true' EXIT

wait_for_title() {
	xdotool search --sync --onlyvisible --limit 1 --name "$1"
}

window=$(wait_for_title '^carta\.md$')
xdotool windowfocus --sync "$window"
xdotool key x ctrl+e ctrl+End Return a ctrl+e
wait_for_title '^\* carta\.md$' >/dev/null
cmp original carta.md

# Both x keystrokes are in View. Undoing the two edits must clear the dirty flag.
xdotool windowsize --sync "$window" 420 480
xdotool key x ctrl+e ctrl+z ctrl+z
wait_for_title '^carta\.md$' >/dev/null
xdotool key ctrl+shift+z ctrl+shift+z ctrl+e ctrl+s ctrl+w
wait "$pid"
trap - EXIT
printf '\r\na' >>original
cmp original carta.md
