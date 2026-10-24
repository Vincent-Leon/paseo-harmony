#!/usr/bin/env bash
# Hands the local daemon's pairing offer to the app on the connected device.
#
# The offer is generated from PASEO_HOME at run time and passed as an ability
# parameter, so no real serverId or daemon key is ever written into this repo.
# The shell hands it to the web app as a pairing link, which asks before it
# connects — the offer is a credential, so connecting stays an explicit tap.
#
# The device screen must be unlocked: in developer mode `aa start` cannot unlock
# it and fails with 10106102.
#
# Not for a daemon with a password (daemon.auth.password). A link opened from
# outside the app is saved without probing the host, so nothing asks for the
# password, and since 0.13.0 the daemon refuses relay clients without it: the
# host is saved and never connects. Pair those in the app instead, by QR code
# or Paste pairing link, which probe first and ask for the password.
set -eo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

bundle="$(python3 -c "
import json,re
raw = open('AppScope/app.json5').read()
print(json.loads(re.sub(r'^\s*//.*$', '', raw, flags=re.M))['app']['bundleName'])
")"

offer="$(node tools/make-offer.mjs)"
echo "Generated a pairing offer (${#offer} chars) for $bundle"

if ! hdc shell aa start -b "$bundle" -m entry -a EntryAbility --ps offer "$offer" 2>&1 | tee /tmp/paseo-pair.log | grep -q "successfully"; then
  if grep -q "10106102" /tmp/paseo-pair.log; then
    echo "Unlock the device screen and run this again." >&2
  else
    cat /tmp/paseo-pair.log >&2
  fi
  exit 1
fi

echo "App launched with the pairing link. Confirm the connection on the device."
