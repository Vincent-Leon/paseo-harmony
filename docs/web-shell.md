# The web shell

What the shell code cannot tell you: why the page is served the way it is, how an alert reaches the
notification shade while the app is in the background, and what to look at on a device when it
does not.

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
single-page app. Every response says `Cache-Control: no-cache`: the bundle changes with the HAP,
and a cached `index.html` naming the previous build's chunks loads a blank page.

## How a background alert reaches the shade

HarmonyOS suspends a backgrounded app within seconds, and its sockets die without a close event.
Four things keep alerts flowing while Paseo is in the background with *Stay connected in
background* on:

1. **A continuous task** (`BackgroundKeeper`). DATA_TRANSFER is the mode a normal profile may hold.
   The system posts a live view for it and cancels a task whose live view never changes, after
   about ten minutes, so it is republished every four. A republish only updates that live view
   when it names the slot and content type `startBackgroundRunning` returned, uses `typeCode` 8
   and the download template; anything else is a second notification, and on HarmonyOS 7 one more
   per refresh. Refreshing needs notification permission, which the task does not imply. It can
   only be started from the foreground; when the system cancels it anyway, the page starts it
   again on the next return. On HarmonyOS 7 none of that is possible: the task's notification has a content
   type outside the public enum, publishing against it fails with 401, and
   `updateBackgroundRunning` refuses DATA_TRANSFER tasks outright (9800005, "do not support
   update"). Measured on a Mate XT 2, the system cancels the task about ten minutes after it
   starts, reports reason 1, and freezes the process. The page restarts the task on the next
   return to the foreground. Ten minutes of background is all a connection gets there, which is
   why push is the real answer.
2. **Page visibility that follows the app** (`src/harmony/visibility.ts` in the Paseo app). The app
   reads presence from `document.visibilityState`. A web view in a backgrounded app does not
   reliably go hidden, and a page that looks present keeps the daemon's alerts in-app, where nobody
   sees them. The shell's lifecycle events set the visibility instead.
3. **Shell-driven keepalive.** The client pings every 10 s from its own timers, and a hidden page's
   timers can be throttled to once a minute, slower than the relay's 45 s idle lease. While the task
   runs, the shell calls into the page every 15 s; each tick pings every connection and reconnects a
   dead one at once. `runJavaScript` is not a timer and is not throttled.
4. **Network changes.** A Wi-Fi to cellular switch kills sockets silently. The shell forwards
   `netAvailable`, and the page probes its connections instead of waiting out a heartbeat.

The alert itself is decided by the page, exactly as on Android with the background connection: the
daemon marks it for this client, or, against a daemon that does not advertise
`alertsOverConnection`, the page alerts whenever it is not in front. The page hands title, body and
data to `notifications.present`.

None of this survives the app being swiped away, a reboot, or the system reclaiming memory. Push
does, and with push the background connection is optional.

## Push

A daemon delivers through Huawei Push Kit when `PASEO_HOME/huawei-push/service-account.json` holds
the service account key from AppGallery Connect. It then lists `huawei` in
`server_info.features.pushProviders`, and the page registers the shell's Push Kit token with it.
When no client is present, the daemon pushes; the system shows the alert even when Paseo is not
running, and a tap opens the agent through the same want parameter as a local notification.

What it takes, once, in AppGallery Connect:

- A HarmonyOS app with the shell's bundle name, with Push Kit enabled under *Grow*.
- A signing profile bound to that app with the Push Kit capability. With DevEco's automatic
  signing that is *Associate with registered application* plus *Enable open capabilities > Push
  Kit*; a profile that is not associated, or was generated before the capability was enabled,
  makes every token request fail with 1000900010. No `client_id` metadata is needed any more.
- A service account key, saved on every daemon host as `huawei-push/service-account.json` under
  `PASEO_HOME`, mode 600. It is a credential: it can push to every device of the project.
- The notification self-classification entitlement for the WORK category. Until it is granted,
  Push Kit files every message as marketing: silent, and a handful per device per day. The
  daemon sends test messages meanwhile (`"testMessage": true` in `huawei-push/options.json`,
  the default), which skip those caps up to 1000 a day per project. Set it to false once the
  entitlement is granted.

### When alerts do not arrive

Every return to the foreground logs the shell's diagnostics:

```
hdc hilog | grep PaseoWeb      # "resumed {...}"
```

- `keeper.active` false, or `keeper.lastLoss` set: the continuous task was refused or cancelled.
  The usual cause is notification permission.
- `ticksSent` growing while `ticksAcknowledged` stays put: the task holds the process, but the web
  view's renderer was frozen anyway. Then the page cannot raise anything in the background, and the
  fix is a native alert channel in ArkTS, which `core/` already has the transport for.
- Both counting up but no alert: the page decided not to alert. Check what the daemon sent with
  remote debugging (below).

## The bridge

The page calls `window.paseoHarmony.post(json)`, an async proxy method, so it never blocks on the
ArkTS thread. The shell answers by evaluating `window.__paseoHarmonyReceive(json)`. Only
`hostInfo()` is synchronous, for the few values the page needs at startup.

```
page -> shell   {"id": 7, "type": "background.start", "payload": {...}}      id 0: no answer wanted
shell -> page   {"kind": "response", "id": 7, "ok": true, "result": {...}, "error": null}
shell -> page   {"kind": "event", "type": "lifecycle", "payload": {"state": "background"}}
```

The shell queues events until the page posts `ready`, because a notification tap that cold-starts
the app arrives long before the bundle has loaded. The page in turn holds events nobody listens to
yet, for the same tap reaching it before the screen that routes it has mounted.

| Requests | Events |
| --- | --- |
| `notifications.request` `.status` `.present` `.dismiss` `.dismissAll` `push.token` | `lifecycle` |
| `background.start` `.stop` `.status` | `back`, answered with `back.result` |
| `scan.qr` `links.open` `clipboard.write` `haptics.tick` | `notification.open` |
| `systemBars.set` `screen.keepOn` `app.background` | `link.open` |
| `tick.ack` `diagnostics` `log` | `tick` `network` `background.lost` |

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
`PaseoBridge`, `PaseoKeeper`, `PaseoNotify`, `PaseoPush`, `PaseoBundle` and `PaseoDownload`; the page's console
warnings and errors under `PaseoWeb`.
