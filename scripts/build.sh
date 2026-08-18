#!/usr/bin/env bash
# Builds the debug HAP. Pass extra hvigor arguments after --, e.g.
#   scripts/build.sh -- --debug
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

"$HVIGORW" --mode module -p module=entry@default -p product=default -p buildMode=debug \
  assembleHap --no-daemon ${@+"$@"}
