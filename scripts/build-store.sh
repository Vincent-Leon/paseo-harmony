#!/usr/bin/env bash
# Builds the AppGallery package: the store product, release mode, as an .app.
#
#   scripts/build-store.sh           # refuses anything AppGallery would reject
#   scripts/build-store.sh --draft   # to look at on a device while things are still missing
#
# It takes the web app from rawfile/web, which has to be the Paseo release this version is named
# after. Signed with the release key, certificate and profile in ~/.paseo-harmony-signing/store
# (README > Signing).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$root/scripts/env.sh"
cd "$root"

draft=false
[[ "${1:-}" == "--draft" ]] && draft=true
problems=()

version="$(node -p "JSON.parse(fs.readFileSync('AppScope/app.json5','utf8')).app.versionName")"
web="entry/src/main/resources/rawfile/web"
if [[ ! -f "$web/index.html" ]]; then
  echo "No web app in $web. Run scripts/sync-web.sh first." >&2
  exit 1
fi
web_version="$(node -p "JSON.parse(fs.readFileSync('$web/paseo-bundle.json','utf8')).version")"
[[ "$web_version" == "$version" ]] || problems+=("the web app is $web_version but the app is $version")
if grep -rn "{{" entry/src/main/resources/rawfile/legal; then
  problems+=("the legal documents still have blanks")
fi
grep -qF "（v${version}）" entry/src/main/resources/rawfile/legal/source.txt || problems+=("legal/source.txt names another version")
signing="${PASEO_STORE_SIGNING_DIR:-$HOME/.paseo-harmony-signing/store}"
for file in release.p12 password release.cer release.p7b; do
  [[ -f "$signing/$file" ]] || problems+=("no $signing/$file")
done

if (( ${#problems[@]} > 0 )); then
  printf 'Not ready for AppGallery: %s\n' "${problems[@]}" >&2
  $draft || exit 1
fi

rm -rf build/outputs/store
"$HVIGORW" --mode project -p product=store -p buildMode=release assembleApp --no-daemon

app="$(find build/outputs/store -name '*.app' | sort | head -1)"
[[ -n "$app" ]] || { echo "No .app produced." >&2; exit 1; }

# The updater and its address must not be in what the store reviews.
hap="$(mktemp -d)"
trap 'rm -rf "$hap"' EXIT
unzip -q "$app" -d "$hap"
for file in "$hap"/*.hap; do
  if unzip -p "$file" ets/modules.abc | grep -aqE "harmony-web\.json|/releases"; then
    echo "The store build contains the web app updater." >&2
    exit 1
  fi
done
if [[ -f "$signing/release.cer" && -f "$signing/release.p7b" ]]; then
  password="$(cat "$signing/password")"
  signed="build/outputs/store/paseo-$version.app"
  java -jar "$DEVECO_SDK_HOME/default/openharmony/toolchains/lib/hap-sign-tool.jar" sign-app \
    -mode localSign -signAlg SHA256withECDSA -keyAlias paseo-release -keyPwd "$password" \
    -keystoreFile "$signing/release.p12" -keystorePwd "$password" \
    -appCertFile "$signing/release.cer" -profileFile "$signing/release.p7b" \
    -inFile "$app" -outFile "$signed"
  [[ -f "$signed" ]] || { echo "Signing failed." >&2; exit 1; }
fi
ls -la build/outputs/store/*.app
