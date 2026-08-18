#!/usr/bin/env bash
# Moves a DevEco-generated signing config out of build-profile.json5 into
# PASEO_SIGNING_DIR, so the repository never holds a keystore path or password.
set -eo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
PASEO_SIGNING_DIR="${PASEO_SIGNING_DIR:-$HOME/.paseo-harmony-signing}"
cd "$root"

mkdir -p "$PASEO_SIGNING_DIR"
chmod 700 "$PASEO_SIGNING_DIR"

node - "$root" "$PASEO_SIGNING_DIR" <<'NODE'
const fs = require('fs');
const path = require('path');

const [root, signingDir] = process.argv.slice(2);
const profilePath = path.join(root, 'build-profile.json5');
const raw = fs.readFileSync(profilePath, 'utf8');

// build-profile.json5 is JSON5 in name only here — DevEco writes plain JSON.
const profile = JSON.parse(raw.replace(/^\s*\/\/.*$/gm, ''));
const configs = profile.app.signingConfigs;

if (!Array.isArray(configs) || configs.length === 0) {
  console.error('No signingConfigs in build-profile.json5. Generate one in DevEco Studio first.');
  process.exit(1);
}

fs.writeFileSync(
  path.join(signingDir, 'signingConfigs.json'),
  `${JSON.stringify(configs, null, 2)}\n`,
  { mode: 0o600 },
);

delete profile.app.signingConfigs;
for (const product of profile.app.products ?? []) delete product.signingConfig;
fs.writeFileSync(profilePath, `${JSON.stringify(profile, null, 2)}\n`);

console.log(`Moved ${configs.length} signing config(s) to ${signingDir}/signingConfigs.json`);
console.log('build-profile.json5 is clean again.');
NODE
