# Shared build environment. DevEco Studio ships every tool this project needs —
# node, ohpm, hvigor, the SDK and a JDK — so nothing has to be installed globally.
# Source this, do not execute it.

DEVECO_APP="${DEVECO_APP:-/Applications/DevEco-Studio.app}"

if [[ ! -d "$DEVECO_APP" ]]; then
  echo "DevEco Studio not found at $DEVECO_APP (override with DEVECO_APP)" >&2
  return 1 2>/dev/null || exit 1
fi

export DEVECO_SDK_HOME="$DEVECO_APP/Contents/sdk"
export JAVA_HOME="$DEVECO_APP/Contents/jbr/Contents/Home"
export PATH="$DEVECO_APP/Contents/tools/node/bin:$DEVECO_APP/Contents/tools/ohpm/bin:$DEVECO_APP/Contents/sdk/default/openharmony/toolchains:$JAVA_HOME/bin:$PATH"

HVIGORW="$DEVECO_APP/Contents/tools/hvigor/bin/hvigorw"

# Signing material lives outside the repo so no keystore or password is ever
# committed. Generate it once in DevEco Studio, then run scripts/adopt-signing.sh.
#
# Only exported once it actually exists: an unset variable means "unsigned HAP",
# while a variable pointing at nothing is treated as a configuration error by
# hvigorfile.ts, so you never think you signed a build that you did not.
PASEO_SIGNING_DIR_DEFAULT="$HOME/.paseo-harmony-signing"
if [[ -n "${PASEO_SIGNING_DIR:-}" ]]; then
  export PASEO_SIGNING_DIR
elif [[ -f "$PASEO_SIGNING_DIR_DEFAULT/signingConfigs.json" ]]; then
  export PASEO_SIGNING_DIR="$PASEO_SIGNING_DIR_DEFAULT"
fi
