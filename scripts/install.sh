#!/usr/bin/env bash
# Builds a signed HAP and installs it on the connected device.
set -eo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

if [[ -z "${PASEO_SIGNING_DIR:-}" || ! -f "$PASEO_SIGNING_DIR/signingConfigs.json" ]]; then
  cat >&2 <<MSG
No signing configuration found (looked in ${PASEO_SIGNING_DIR:-$HOME/.paseo-harmony-signing}).

Generate one once in DevEco Studio (File > Project Structure > Signing Configs >
Automatically generate signature), then run scripts/adopt-signing.sh to move the
generated config out of build-profile.json5 and into that directory.
MSG
  exit 1
fi

"$HVIGORW" --mode module -p module=entry@default -p product=default -p buildMode=debug \
  assembleHap --no-daemon

hap="$(find "$root/entry/build/default/outputs/default" -name '*.hap' ! -name '*unsigned*' | head -1)"
if [[ -z "$hap" ]]; then
  echo "No signed HAP produced. Check the signing configuration." >&2
  exit 1
fi

hdc install -r "$hap"

# Installing does not restart a running app, so without this the device keeps
# executing the previous build and the change under test silently does nothing.
hdc shell aa force-stop "$(python3 -c "
import json,re
raw = open('AppScope/app.json5').read()
print(json.loads(re.sub(r'^\s*//.*$', '', raw, flags=re.M))['app']['bundleName'])
")" >/dev/null 2>&1 || true
