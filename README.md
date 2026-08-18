# Paseo for HarmonyOS

A native HarmonyOS NEXT client for [Paseo](https://github.com/getpaseo/paseo), replacing the
"open app.paseo.sh in the browser" PWA workaround.

HarmonyOS cannot run WireGuard, so the Tailscale direct-connect route in the upstream docs is
unavailable and the E2E-encrypted relay is the only transport. That makes the relay protocol —
not the UI — the load-bearing part of this port.

## Status

M0 technical validation. Nothing here is a usable client yet.

| Check | State | Evidence |
| --- | --- | --- |
| **V1** NaCl primitives in ArkTS | **done, on device** | 709 cross-checks against tweetnacl 1.0.3 on Node, byte-identical both ways; 27/27 hypium on a GRL-AL10 |
| **V2** encrypted relay transport | **done, on device** | phone → self-hosted relay → daemon: both handshakes and `server_info` in ~1.2s, held past the 45s socket lease |
| **V3** Push Kit channel (needs a daemon-side push provider) | not started | |
| **V4** ArkWeb + xterm.js terminal stream | not started | |

Measured on device (HarmonyOS 6.1.0.135, API 24), XSalsa20-Poly1305 over 4 KiB × 200 rounds:

```
seal  607 ms  (1318 KiB/s)      X25519 public key derivation   ~8 ms
open  615 ms  (1301 KiB/s)      shared key agreement           ~8 ms
```

That settles the port question the other way round from what was expected: a pure-ArkTS tweetnacl is
fast enough for JSON messaging and terminal streams, so V4 does not need a NAPI drop to C. Revisit
only if bulk file transfer lands.

[docs/relay-transport.md](docs/relay-transport.md) records what the transport code cannot tell you
on its own: the two handshakes, the framing rule that reads backwards, what backgrounding does to a
socket, and the platform's differences from a browser WebSocket.

## Layout

```
entry/src/main/ets/core/crypto/
  NaclLowLevel.ets   generated — Curve25519 + XSalsa20-Poly1305, ported from tweetnacl
  NaclBox.ets        box API (before/after/open) — no platform dependency, runs on Node too
  Random.ets         CSPRNG from CryptoArchitectureKit
  Crypto.ets         wire-compatible with packages/relay/src/crypto.ts
  CryptoVectors.ets  generated — fixed vectors and a synthetic pairing offer
  SelfTest.ets       on-device self-check, also the first throughput baseline
entry/src/main/ets/core/transport/
  ConnectionOffer.ets  pairing link parsing (two base64 alphabets in one string)
  RelayEndpoint.ets    where to connect and who to trust
  WebSocketTransport.ets  @ohos.net.webSocket, with the platform's sharp edges absorbed
  EncryptedChannel.ets    e2ee_hello/e2ee_ready, framing, channel state
  DaemonConnection.ets    hello/server_info and liveness
entry/src/main/ets/core/storage/
  PairingStore.ets     the client id has to be stable across launches
entry/src/ohosTest/  hypium suite (needs a wired device)
tools/               the porter, the cross-validator, the vector generator, the relay probe
```

## Why the crypto is generated, not hand-written

tweetnacl's fast implementation is ~1500 lines of unrolled Salsa20 rounds, unrolled field
multiplication and Poly1305-donna. Transcribing that by hand is how you end up with a cipher that is
wrong in one limb and passes a smoke test. `tools/port-tweetnacl.mjs` does mechanical rewrites only
(`var` → `let`, truthiness → explicit comparisons, signatures → typed), asserts that every
substitution hit the expected number of sites, and pins the upstream file hash. A new tweetnacl
release fails the port loudly instead of silently porting different code.

`tools/verify-port.mjs` then compiles the real `.ets` output with `tsc` and runs it against
tweetnacl on Node — the ported code itself, not a re-implementation of it.

## Build

DevEco Studio supplies every tool: node, ohpm, hvigor, the SDK, and a JDK. Nothing needs to be
installed globally.

```bash
ohpm install                 # once, plus `cd entry && ohpm install`
scripts/build.sh             # debug HAP
scripts/install.sh           # signed HAP onto the connected device
scripts/test.sh              # hypium suite on device (unlock the screen first)
scripts/pair-device.sh       # hand the local daemon's offer to the app
scripts/tap.sh Connect       # drive the M0 screen from the command line

cd tools && npm install
npm run port                 # regenerate NaclLowLevel.ets from tweetnacl
npm run verify               # cross-check the port against tweetnacl on Node
npm run vectors              # regenerate the fixed device-side vectors
```

## Signing

`assembleHap` produces an unsigned HAP without any configuration, which is enough to verify that
everything compiles. Installing on a device needs a debug profile from AppGallery Connect, which
DevEco generates for you:

1. Open this project in DevEco Studio, then *File > Project Structure > Signing Configs* and tick
   *Automatically generate signature*. DevEco writes the keystore path and its cleartext passwords
   into `build-profile.json5`.
2. Run `scripts/adopt-signing.sh`. It moves that block to `~/.paseo-harmony-signing/signingConfigs.json`
   (mode 600) and leaves `build-profile.json5` clean, so no key material can reach a commit.
3. `scripts/install.sh` builds a signed HAP and installs it with `hdc`.

`hvigorfile.ts` splices the external config back in at build time. Pointing `PASEO_SIGNING_DIR` at a
directory with no `signingConfigs.json` is a hard error rather than a silent fallback to unsigned —
you should never believe you signed a build that you did not.

## Upstream

Tracks `getpaseo/paseo`. The relay wire format this implements lives in `packages/relay/src/crypto.ts`
and `packages/relay/src/encrypted-channel.ts`. Push notifications will need a daemon-side change:
upstream calls Expo Push, which cannot reach HarmonyOS devices, so the daemon needs a pluggable push
provider with a HarmonyOS Push Kit implementation.
