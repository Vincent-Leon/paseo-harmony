#!/usr/bin/env bash
# Builds the Paseo web app for this shell and copies it into rawfile/web.
#
#   scripts/sync-web.sh /path/to/paseo        # a Paseo checkout with the fork patches applied
#   PASEO_CHECKOUT=/path/to/paseo scripts/sync-web.sh
#
# The checkout is built with PASEO_WEB_PLATFORM=harmony, so Metro picks the
# app's *.harmony.ts modules over *.web.ts — that is where the page talks to
# this shell. A plain web build runs, but without notifications, background
# connection, QR scanning or the back gesture.
#
# The checkout needs its npm dependencies installed (npm ci at its root).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
paseo="${1:-${PASEO_CHECKOUT:-}}"
if [[ -z "$paseo" || ! -f "$paseo/packages/app/package.json" ]]; then
  echo "usage: scripts/sync-web.sh <paseo-checkout>  (or set PASEO_CHECKOUT)" >&2
  exit 2
fi
paseo="$(cd "$paseo" && pwd)"
app="$paseo/packages/app"
target="$root/entry/src/main/resources/rawfile/web"

if ! grep -rqs "paseoHarmony" "$app/src/harmony" 2>/dev/null; then
  echo "$paseo has no src/harmony host module. Apply the fork patches first." >&2
  exit 1
fi

echo "Building the web app from $paseo"
(cd "$app" && PASEO_WEB_PLATFORM=harmony npm run build:web)

dist="$app/dist"
[[ -f "$dist/index.html" ]] || { echo "No index.html in $dist" >&2; exit 1; }

rm -rf "$target"
mkdir -p "$target"
cp -R "$dist/." "$target/"

version="$(node -p "require('$app/package.json').version")"
revision="$(git -C "$paseo" rev-parse --short HEAD)"
describe="$(git -C "$paseo" describe --tags --always 2>/dev/null || echo "$revision")"
node - "$target/paseo-bundle.json" "$version" "$revision" "$describe" <<'NODE'
const fs = require('fs');
const [file, version, revision, describe] = process.argv.slice(2);
fs.writeFileSync(file, `${JSON.stringify({ version, revision, describe, builtAt: new Date().toISOString() }, null, 2)}\n`);
NODE

echo "Copied $(find "$target" -type f | wc -l | tr -d ' ') files ($(du -sh "$target" | cut -f1)) into rawfile/web"
echo "Web app $version ($describe)"
