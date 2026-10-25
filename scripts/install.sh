#!/usr/bin/env bash
# Builds a signed HAP and installs it on the connected device.
#
#   scripts/install.sh                          # the only connected device
#   PASEO_DEVICE=<serial> scripts/install.sh    # one of several (hdc list targets)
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

bundle="$(python3 -c "
import json,re
raw = open('AppScope/app.json5').read()
print(json.loads(re.sub(r'^\s*//.*$', '', raw, flags=re.M))['app']['bundleName'])
")"

device=()
if [[ -n "${PASEO_DEVICE:-}" ]]; then
  device=(-t "$PASEO_DEVICE")
fi

# hdc exits 0 even when the device refuses the HAP, so success is read from its
# output. 9568423 means this device's UDID is not in the debug profile: generate
# the signature again in DevEco with the device connected (README > Signing).
output="$(hdc "${device[@]}" install -r "$hap" 2>&1)"
echo "$output"
if ! grep -q "install bundle successfully" <<<"$output"; then
  echo "Install failed." >&2
  exit 1
fi

# Installing does not restart a running app, so without this the device keeps
# executing the previous build and the change under test silently does nothing.
hdc "${device[@]}" shell aa force-stop "$bundle" >/dev/null 2>&1 || true
hdc "${device[@]}" shell aa start -b "$bundle" -a EntryAbility >/dev/null 2>&1 || true
