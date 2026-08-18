#!/usr/bin/env bash
# Builds, installs and runs the hypium suite on a connected device.
#
# The suite runs as an instrumented test: hvigor generates a TestAbility that
# calls Hypium.hypiumTest with entry/src/ohosTest/ets/test/List.test.ets, and
# `aa test` drives it through the runner declared in ohosTest/module.json5.
set -eo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

bundle="$(python3 -c "
import json,re
raw = open('AppScope/app.json5').read()
print(json.loads(re.sub(r'^\s*//.*$', '', raw, flags=re.M))['app']['bundleName'])
")"

if ! hdc list targets | grep -qv '^\s*$\|Empty'; then
  echo "No HarmonyOS device connected. Connect one and enable USB debugging." >&2
  exit 1
fi

if [[ -z "${PASEO_SIGNING_DIR:-}" ]]; then
  echo "Instrumented tests need a signed HAP. See README > Signing." >&2
  exit 1
fi

"$HVIGORW" --mode module -p module=entry@ohosTest -p product=default assembleHap --no-daemon

hap="$(find "$root/entry/build/default/outputs/ohosTest" -name '*-signed.hap' | head -1)"
[[ -n "$hap" ]] || { echo "No signed test HAP produced." >&2; exit 1; }

hdc install -r "$hap"

# `aa test` exits 0 even when the run never started or tests failed, so the
# result has to be read out of the report stream.
log="$(mktemp -t paseo-ohostest)"
hdc shell aa test -b "$bundle" -m entry_test -s unittest OpenHarmonyTestRunner -s timeout 120000 | tee "$log"

if grep -q "10106102" "$log"; then
  echo >&2
  echo "The device screen is locked. In developer mode the test runner cannot unlock it." >&2
  echo "Unlock the device and run this again." >&2
  exit 1
fi

result="$(grep -o 'Tests run: .*' "$log" | tail -1)"
if [[ -z "$result" ]]; then
  echo >&2
  echo "The test run produced no result line — the suite never started." >&2
  exit 1
fi

echo
echo "$result"
if [[ "$result" =~ Failure:\ 0,\ Error:\ 0 ]]; then
  exit 0
fi
echo "Test run reported failures or errors." >&2
exit 1
