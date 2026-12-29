# Paseo for HarmonyOS

A HarmonyOS NEXT app for [Paseo](https://github.com/getpaseo/paseo): an ArkWeb shell around the
Paseo web app, plus the device services a browser tab cannot reach.

The web app is the same code the desktop app runs. Agents, git, terminals and files all live on the
daemon, so the client is UI and a WebSocket. Running that UI in a web view gives the whole feature
set and the responsive layouts for every screen size at once: a folded phone gets the compact
layout, an unfolded foldable, a tablet or a 2in1 gets the split one. What a tab lacks, the shell
supplies over a bridge:

| Capability | How |
| --- | --- |
| Alerts when an agent finishes or needs permission | Huawei Push Kit through the daemon, whether Paseo runs or not; local notifications while it is open; a tap opens the agent |
| Pairing | Scan Kit for the daemon's QR code; `paseo://` and pairing links from outside |
| Back gesture | Closes the top overlay, then sheets and panels, then goes back, then leaves |
| Dictation and voice | Microphone permission for `getUserMedia`; the screen stays on in voice mode |
| Attachments and downloads | System photo and document pickers; downloads end in a save dialog |
| Links | Opened in the system browser |
| Theme | Status bar and window colours follow the app's theme |
| Rotation | A folded phone stays in portrait, unfolded it rotates; Settings > General turns it off |
| Updates | Direct build: the web app updates from signed bundles in the Paseo fork's releases. Store build: with the app, through AppGallery |

[docs/web-shell.md](docs/web-shell.md) records why the shell is built the way it is: the origin it
serves from, how the web app updates, how background alerts reach the shade, the bridge protocol,
and what to check on a device when something does not arrive.

## Layout

```
entry/src/main/ets/
  entryability/EntryAbility.ets  lifecycle, notification taps, deep links
  pages/Shell.ets                the web view and its callbacks
  shell/
    WebBundle.ets                serves the web bundle under http://localhost:6767
    BundleSource.ets             the bundle built into the HAP
    WebUpdates.ets               which bundle is served; each product brings its own
    Consent.ets, Legal.ets       the store build's consent, and the legal documents
    Bridge.ets                   window.paseoHarmony and the message protocol
    ShellHost.ets                request handlers, lifecycle, back, network, system bars
    FoldRotation.ets             portrait while a foldable phone is folded
    Notifications.ets            local notifications
    DeviceServices.ets           permissions, pickers, Scan Kit, clipboard, links
    WebDownloads.ets             downloads and the save dialog
    PushKit.ets                  the Push Kit token
  core/                          the M0 native relay client: NaCl in ArkTS and the transport
entry/src/direct/ets/flavor/            the direct build: downloads and verifies web bundles
entry/src/store/ets/flavor/             the store build: the built-in bundle only
entry/src/main/resources/rawfile/web/   the built-in web bundle (generated, not committed)
entry/src/main/resources/rawfile/legal/ the privacy policy, the terms and the licences
```

The page side lives in the Paseo app as `src/harmony/` and the `*.harmony.ts` modules beside the
files they replace. They are a patch in the Paseo fork's patch stack until upstream takes a
HarmonyOS platform.

## Build

DevEco Studio supplies every tool: node, ohpm, hvigor, the SDK, and a JDK. Nothing needs to be
installed globally.

```bash
ohpm install && (cd entry && ohpm install)   # once
scripts/sync-web.sh /path/to/paseo           # build the web app into rawfile/web
scripts/build.sh                             # debug HAP
scripts/build-store.sh                       # the .app for AppGallery
scripts/install.sh                           # signed HAP onto the connected device
scripts/test.sh                              # hypium suite on device (unlock the screen first)
scripts/pair-device.sh                       # hand the local daemon's pairing link to the app
```

`sync-web.sh` takes a Paseo checkout with the fork patches applied and its npm dependencies
installed. Build it from the same release your daemons run: the web app and the daemon speak one
protocol, and an app newer than its daemon only works as far as the daemon advertises.

The M0 tooling for the native crypto port still works:

```bash
cd tools && npm install
npm run port                 # regenerate NaclLowLevel.ets from tweetnacl
npm run verify               # cross-check the port against tweetnacl on Node
npm run vectors              # regenerate the fixed device-side vectors
```

## Signing

`assembleHap` produces an unsigned HAP without any configuration, which is enough to verify that
everything compiles. Installing on a device needs a debug profile from AppGallery Connect, which
DevEco generates for you:

1. Connect the device, open this project in DevEco Studio, then *File > Project Structure > Signing
   Configs* and tick *Automatically generate signature*. DevEco writes the keystore path and its
   cleartext passwords into `build-profile.json5`.
2. Run `scripts/adopt-signing.sh`. It moves that block to `~/.paseo-harmony-signing/signingConfigs.json`
   (mode 600) and leaves `build-profile.json5` clean, so no key material can reach a commit.
3. `scripts/install.sh` builds a signed HAP and installs it with `hdc`.

A debug profile lists the devices it may install on. A new device needs the signature generated
again with that device connected.

`hvigorfile.ts` splices the external config back in at build time. Pointing `PASEO_SIGNING_DIR` at a
directory with no `signingConfigs.json` is a hard error rather than a silent fallback to unsigned —
you should never believe you signed a build that you did not.

The store build is signed apart from that, with `~/.paseo-harmony-signing/store`: `release.p12` and
`password` are the release key, and AppGallery Connect issues `release.cer` (a release certificate)
from `release.csr` and then `release.p7b` (a release profile for this bundle name). The certificate file has to
hold the whole chain, this one first, then Huawei's intermediate and root. The key signs
every update, so back up the directory.

## Licence

Apache-2.0, like Paseo; see [LICENSE](LICENSE). This is a community client, not an official Paseo
build. The Paseo name and icon belong to their owner and are not covered by the licence.

## Upstream

Tracks `getpaseo/paseo`. Push needs the daemon's pluggable push providers with the Huawei
provider, which the Paseo fork carries as patches until upstream takes them; the AppGallery
Connect setup is in [docs/web-shell.md](docs/web-shell.md#push).
