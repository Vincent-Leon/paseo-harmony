# The web shell

What the shell code cannot tell you: why the page is served the way it is, how the web app updates
without a new HAP, how an alert reaches the notification shade while the app is in the background,
and what to look at on a device when it does not.

## The origin is `http://localhost:6767`, forever

The bundle in `rawfile/web` is answered from `onInterceptRequest` under that origin. Nothing listens
on the device; the interceptor is the server. Every part of the choice is load-bearing:

- **Secure context.** localhost counts as one, so `getUserMedia` (dictation, voice), the async
  clipboard and `crypto.randomUUID` work. A `resource://` or `file://` page has none of them, and the
  app refuses to start the microphone outside a secure context.
- **No mixed-content blocking.** The page is plain http, so a daemon on the LAN can be reached over
  `ws://`. From an https origin the browser would block it.
- **The daemon's origin check.** A daemon accepts WebSocket upgrades from a fixed list plus
  `cors.allowedOrigins`, and the list always holds `http://localhost:<its port>`, the origin of its
  own web UI. With the default port 6767 a direct connection needs no configuration. A daemon on
  another port needs `http://localhost:6767` in its `cors.allowedOrigins`. Relay connections never
  meet the check; the relay does not look at origins.
- **Storage is keyed by origin.** The host registry, the client id and every setting live in the
  page's localStorage and IndexedDB. Change the origin and the next install is an empty app.

Unknown paths without a file extension get `index.html`, so a reload on a deep route boots the
single-page app. Every response says `Cache-Control: no-cache`: the bundle changes with every HAP
and every download, and a cached `index.html` naming another build's chunks loads a blank page.

## Two products

`default` is installed by hand and `store` goes to AppGallery. They share a bundle name, so a device
holds one of them, and going from one to the other loses the pairings: the signatures differ, which
forces an uninstall. AppGallery's review guide is what sets them apart:

- **No code from elsewhere (3.13).** The store build has no updater in it at all: each product
  compiles its own `flavor/Flavor.ets`, and `scripts/build-store.sh` fails if the updater turns up in
  the package. The page reads `distribution` from `hostInfo()` and, on `store`, never fetches the
  client code of plugins and hides their settings.
- **Consent first (7.5).** `pages/Welcome` comes before the web app, so nothing connects, asks for a
  permission or fetches a push token until the policy is accepted. Raise `LEGAL_VERSION` when a
  change to the documents needs accepting again.
- **The version is the Paseo release's.** `versionCode` is 1, the minor in three digits, the
  patch in two, and one digit for shell-only rebuilds: 0.22.4 is 1022040.

## Web app updates

This is the direct build. Only a change to the shell needs a new HAP. The web app updates from the Paseo fork's latest
release, which carries `harmony-web.zip`, the manifest `harmony-web.json` naming the zip's size and
SHA-256, and `harmony-web.json.sig`. The shell checks 15 seconds after it comes to the front, at
most every six hours, and 30 minutes after a check that failed.

- **A signature decides what runs.** The manifest counts only if it verifies against the Ed25519
  key pinned in `BundleUpdater.ets` (`src/direct`), and the zip only if it matches the manifest. GitHub and the
  network are not trusted, so a mirror would be as safe as the release. The private key and its
  rotation are in the fork's `.fork/README.md`.
- **The newest compatible bundle by build time is served**, the built-in one included, so a HAP
  installed from a newer checkout serves its own bundle. A download takes over at the next launch,
  never under a running page.
- **A bundle that does not boot is dropped.** If the page has not posted `ready` 30 seconds after it
  started loading, counted while the app is in front, the shell marks the bundle bad, never serves
  it again, and reloads with the built-in one.
- **`SHELL_API` gates what a bundle may expect.** A bundle states the level it needs (from
  `.fork/harmony-shell-api` in the fork) and a shell below it keeps the bundle it has. Raise both
  together when the page starts relying on something new in the shell.

From mainland mobile networks GitHub often does not answer: a check on cellular hung for 112 s and
failed with code 2300056, while the same check on Wi-Fi got its answer in five seconds. The retry
after 30 minutes picks the update up once the device is on Wi-Fi.

Debug builds answer `bundle.check`, which checks at once and takes an optional `releases` URL. To
try a bundle before it is released, serve a directory laid out like the release
(`latest/download/harmony-web.json` and `.sig`, `download/<tag>/harmony-web.zip`), forward it with
`hdc rport tcp:8899 tcp:8899`, and pass `http://127.0.0.1:8899`. The signature is checked all the
same, so sign the manifest with `.fork/sign-harmony-web.mjs`. `diagnostics` reports the bundle in
use and the last check's result.

## How an alert reaches the shade

Push carries every alert while Paseo is not in front. HarmonyOS freezes a backgrounded app within
seconds, and a connection cannot be kept past that: a DATA_TRANSFER continuous task is the only
mode a normal profile may hold, and on HarmonyOS 7 the system cancels it about ten minutes after it
starts and allows no update that would extend it. Measured on a Mate XT 2, an earlier version
kept one and lost it every time; push does not need the app to run at all.

What the page does around it:

- **Visibility follows the app** (`src/harmony/visibility.ts` in the Paseo app). The app reads
  presence from `document.visibilityState`, and a web view in a backgrounded app does not reliably
  go hidden. The shell's lifecycle events set it instead.
- **Connections drop on the way out.** A frozen page's sockets go silent without closing, so a
  daemon would keep counting the phone as present, recently used, and hand it an in-app alert nobody
  receives, until the relay lease ran out. The page suspends every daemon client on `background`,
  so the daemon pushes from that moment, and resumes them on `active`.
- **Network changes** are forwarded; the page probes its connections instead of waiting out a
  heartbeat after a Wi-Fi to cellular switch.

While Paseo is in front, an alert for another agent becomes a local notification the page asks the
shell for (`notifications.present`).

## Push

A daemon delivers through Huawei Push Kit when `PASEO_HOME/huawei-push/service-account.json` holds
the service account key from AppGallery Connect. It then lists `huawei` in
`server_info.features.pushProviders`, and the page registers the shell's Push Kit token with it.
The daemon pushes every alert to every registered device, including while you use Paseo on another
one. The device that shows the alert in-app is left out, and nothing goes out while you are looking
at that agent. The system shows the alert even when Paseo is not running, and a tap opens the agent
through the same want parameter as a local notification. `"pushWhilePresent": false` in
`huawei-push/options.json` restores the daemon's own rule: push only when no client was used in
the last three minutes.

What it takes, once, in AppGallery Connect:

- A HarmonyOS app with the shell's bundle name, with Push Kit enabled under *Grow*.
- A signing profile bound to that app with the Push Kit capability. With DevEco's automatic
  signing that is *Associate with registered application* plus *Enable open capabilities > Push
  Kit*; a profile that is not associated, or was generated before the capability was enabled,
  makes every token request fail with 1000900010. No `client_id` metadata is needed any more.
- A service account key, saved on every daemon host as `huawei-push/service-account.json` under
  `PASEO_HOME`, mode 600. It is a credential: it can push to every device of the project. The key
  lives under Developer Center > ID, certificates and profiles > Credentials > Project credentials
  > Service account credentials; tick *Generate public and private keys* before confirming, or the
  downloaded JSON holds no private key.
- The notification self-classification entitlement for the WORK category. Until it is granted,
  Push Kit files every message as marketing: silent, and a handful per device per day. The
  daemon sends test messages meanwhile (`"testMessage": true` in `huawei-push/options.json`,
  the default), which skip those caps up to 1000 a day per project. Set it to false once the
  entitlement is granted.

### When alerts do not arrive

- No `Registered push token` with `provider: huawei` in the daemon log: the host lacks the
  service account key, or the page got no token. Ask the shell for one over remote debugging
  (`push.token`); its `detail` names the Push Kit error.
- `Sending push notification` but nothing on the phone: look for `Push Kit API error` right after
  it. Marketing caps show up as accepted messages that never arrive.
- No `Sending push notification` at all: you were looking at that agent, the alert was an error
  (errors never push), or the daemon predates the push-while-present patch and a client was used
  in the last three minutes, so that client got the alert in-app instead.

## The bridge

The page calls `window.paseoHarmony.post(json)`, an async proxy method, so it never blocks on the
ArkTS thread. The shell answers by evaluating `window.__paseoHarmonyReceive(json)`. Only
`hostInfo()` is synchronous, for the few values the page needs at startup.

```
page -> shell   {"id": 7, "type": "notifications.present", "payload": {...}}  id 0: no answer wanted
shell -> page   {"kind": "response", "id": 7, "ok": true, "result": {...}, "error": null}
shell -> page   {"kind": "event", "type": "lifecycle", "payload": {"state": "background"}}
```

The shell queues events until the page posts `ready`, because a notification tap that cold-starts
the app arrives long before the bundle has loaded. The page in turn holds events nobody listens to
yet, for the same tap reaching it before the screen that routes it has mounted.

| Requests | Events |
| --- | --- |
| `notifications.request` `.status` `.present` `.dismiss` `.dismissAll` | `lifecycle` |
| `push.token` `scan.qr` `links.open` `clipboard.write` `haptics.tick` | `back`, answered with `back.result` |
| `systemBars.set` `screen.keepOn` `rotation.status` `rotation.set` `app.background` `legal.open` | `notification.open` `link.open` |
| `diagnostics` `log` `bundle.check` (debug builds) | `network` |

Notification taps reach the page as the `paseo:web-notification-click` event a browser
notification click raises, so the app routes them with code that exists on every release.

## Page-side variants

The Paseo app builds with `PASEO_WEB_PLATFORM=harmony`, and Metro prefers `*.harmony.ts` over
`*.web.ts` for local imports. Three rules come with it:

- **A variant replaces the whole file.** TypeScript only sees the base, so a missing export would be
  `undefined` in this build alone. Every variant ends with `assertCoversExports`, which fails the
  typecheck instead.
- **npm packages cannot be overlaid**, only local modules. Wrap the package in a module under `src/`
  first, as `utils/keep-awake.ts` does for expo-keep-awake.
- **Route files cannot be overlaid.** expo-router treats `pair-scan.harmony.tsx` as a new route, so
  route files branch inline on what the variant provides.

## Back

The gesture is always consumed by the page's `onBackPress`. The page then tries, in order: the top
overlay's Escape handler, the handlers Android's hardware Back would run (sheets, the compact
explorer), and history. If nothing took it within 600 ms, or nothing was left, the shell moves the
app to the background, which is what Back does at the root of an Android app.

## Debugging

Debug builds enable web debugging. With the app in front:

```bash
hdc shell "cat /proc/net/unix" | grep devtools      # find webview_devtools_remote_<pid>
hdc fport tcp:9222 localabstract:webview_devtools_remote_<pid>
```

Then open `chrome://inspect` and add `localhost:9222`. The shell logs under `PaseoShell`,
`PaseoBridge`, `PaseoNotify`, `PaseoPush`, `PaseoBundle` and `PaseoDownload`; the page's console
warnings and errors under `PaseoWeb`.
