#!/usr/bin/env bash
# Taps a control by its label on the connected device.
#
# Coordinates are re-read from the live layout on every call: the M0 screen
# appends log lines as it works, so a position captured a moment ago is usually
# already wrong. Fails loudly when the control is missing or disabled rather
# than tapping whatever happens to occupy that spot.
#
#   scripts/tap.sh Connect
set -eo pipefail

label="${1:?usage: tap.sh <button label>}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"

remote=/data/local/tmp/paseo-layout.json
local_copy="$(mktemp -t paseo-layout)"
hdc shell uitest dumpLayout -p "$remote" >/dev/null 2>&1
hdc file recv "$remote" "$local_copy" >/dev/null 2>&1

read -r x y state <<<"$(python3 - "$local_copy" "$label" <<'PY'
import json, re, sys

layout, label = sys.argv[1], sys.argv[2]
match = None

def walk(node):
    global match
    a = node.get('attributes', {})
    if (a.get('text') or '').strip() == label and a.get('type') == 'Button':
        m = re.match(r'\[(\d+),(\d+)\]\[(\d+),(\d+)\]', a.get('bounds', ''))
        if m:
            x0, y0, x1, y1 = (int(g) for g in m.groups())
            match = ((x0 + x1) // 2, (y0 + y1) // 2, a.get('enabled', 'unknown'))
    for child in node.get('children', []):
        walk(child)

walk(json.load(open(layout)))
print(f"{match[0]} {match[1]} {match[2]}" if match else "0 0 missing")
PY
)"

if [[ "$state" == "missing" ]]; then
  echo "No button labelled '$label' is on screen. Scroll to it first." >&2
  exit 1
fi
if [[ "$state" != "true" ]]; then
  echo "Button '$label' is disabled." >&2
  exit 1
fi

hdc shell uitest uiInput click "$x" "$y" >/dev/null 2>&1
echo "Tapped '$label' at $x,$y"
