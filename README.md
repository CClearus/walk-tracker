# Walk Tracker (web app + Garmin Venu 4 41mm)

Live app: **https://cclearus.github.io/walk-tracker/**

A phone web app (**RUNO**) that tracks walks on a light-green map. Sign in with email and password (RUNO
accounts live on the same server as the Garmin relay): your walks are saved to your account and follow you to
any device. Walks recorded offline wait in the browser and upload when the server answers. Google sign-in and
password-reset email are not wired up yet.

Two modes:

Pick the source with the small **📱 โทรศัพท์ / ⌚ Garmin** switch above ▶.

| | 📱 Phone mode (default) | ⌚ Garmin mode |
|---|---|---|
| Start | ▶ on the web app | ▶ on the web app (unlocks once the watch app is open, connected and has GPS), or START on the watch |
| GPS from | the phone | the watch (live every 3 s) |
| Pause / stop | web app | web app or watch |
| Walks saved | in your account (cloud, or `pc/walks/` with the PC server) | in the account the watch is linked to |
| Needs the PC | no | no (cloud relay) |

Garmin mode runs **without the PC**: watch → phone (Bluetooth, Garmin Connect app) → internet →
cloud relay (Cloudflare Worker) ← web app on the phone. The relay needs a **secret key** (walks are
location history). The key is never in this repository: the watch gets it from its private beta build or
its settings. Opening the private link `…/walk-tracker/?key=…` once while signed in links the watch to your
account (or tap the status bar and type the key). Other accounts can't see or control the watch.

A thin **Garmin status bar** at the top of the app shows the real watch state. While the Walk Tracker
app is open, the watch says "I'm here" every 4 s, so the bar shows "นาฬิกาเชื่อมต่อแล้ว · GPS พร้อม ·
แบต 81%", or "นาฬิกายังไม่เชื่อมต่อ" if the app is closed or the phone link is down. Tap it to set a
server address and key.

On the watch, two lights at the top: **GPS** (red = searching, yellow = weak, green = good) and **Web**
(green = the server answered through the phone). The line under the distance says what's wrong, e.g.
"Go outside for GPS" or "No phone: open Garmin Connect". Web error **-104** = the watch has no Bluetooth
link to the phone's Garmin Connect app (the only way a watch app reaches the internet).

```
docs/            the web app (what GitHub Pages publishes)
  index.html       app: both modes, map, history, heading beam
  preview.html     phone-size frames for testing on the PC (with Demo GPS)
cloud/           cloud relay: Cloudflare Worker + Durable Object (same API as pc/server.py)
  src/index.js     the relay
  wrangler.toml    deploy config  (npx wrangler deploy)
  login.bat        Cloudflare sign-in helper
source/          watch app (Monkey C)
resources/       watch strings, icon, settings "Server URL" + "Key"
                 (resources/properties/properties.xml holds the defaults incl. the key: NOT on GitHub,
                  copy properties.example.xml)
pc/
  server.py        optional local server (same API, no key), serves docs/
  sample-walk.gpx  60-minute fake walk for the simulator
runo.bat         menu: 1 = test on this PC (server + preview), 2 = deploy cloud + push to GitHub
GARMIN-TEST.md   step by step: test with the Garmin simulator and with the real watch
build-watch.bat  builds bin\WalkTracker.prg (USB sideload) + bin\WalkTracker.iq (store)
run.bat          build watch app + start PC server + simulator + preview page
tunnel.bat       temporary public HTTPS address for the PC server
HANDOFF.md       full project state and notes for continuing work (also for Claude)
```

## Test on the PC
1. `run.bat` opens http://localhost:8765/preview (phone-size frames).
2. **Phone mode:** "Demo GPS" is on by default (a PC has no GPS): press ▶, watch it walk, pause, stop.
3. **Garmin mode:** in the simulator load `pc/sample-walk.gpx` (Data Source: FIT/GPX Playable File → Load
   File → ▶ bottom-left), press START on the watch. The watch build sends to the cloud relay by default;
   the page shows it once it has the key (private link, or tap the status bar).

## Phone
Open the private link once (it stores the key and removes it from the address bar), then use
https://cclearus.github.io/walk-tracker/ normally. "Add to Home Screen" gives an app icon.
Phone mode: keep the screen on while walking; browsers pause GPS for pages when the screen locks.
Pressing ▶ locks the map onto you; the blue beam shows where you face (compass; iPhone asks permission).

## Put the app on the real watch (no USB): Connect IQ beta app
A beta app is uploaded to the Connect IQ Store but **only your Garmin account can see it**. It skips
Garmin's review and installs over Bluetooth from your phone.
1. Build the package: VS Code **Ctrl+Shift+P → Monkey C: Export Project**, or
   `monkeyc -e -r -f monkey.jungle -o bin\WalkTracker.iq -y %USERPROFILE%\.garmin\developer_key.der`
2. https://apps.garmin.com/developer/ (same Garmin account as the watch) → **Upload an App** →
   `bin\WalkTracker.iq` → tick **Beta App** → name/description → submit.
3. Phone: **Connect IQ** app (same account) → find *Walk Tracker* → **Install**. It syncs over Bluetooth.
4. Server URL and Key are already built in (cloud relay). They can be changed in the phone app:
   Walk Tracker → Settings.
5. Updates: export a new `.iq`, upload as a new version of the same beta app. Keep
   `%USERPROFILE%\.garmin\developer_key.der`: updates must be signed with the same key.

The phone must be connected to the watch (Garmin Connect app) during a walk for live updates; the final
upload retries with RETRY if it was offline.

## Cloud relay
- Deploy: `cd cloud && npx wrangler deploy` (account login: `login.bat`).
- Key: `npx wrangler secret put API_KEY`. Pipe it without a newline: `printf %s "KEY" | npx wrangler secret put API_KEY`.
- Free plan: 100k requests/day. The page polls every 5 s when idle (1 s during a walk) and stops while hidden.

## Simulator notes
- **Settings → Use Device HTTPS Requirements** must be off for the plain-http PC server
  (set in `%APPDATA%\Garmin\ConnectIQ\simulator.ini`: `UseHttpsRequirements=0`), otherwise `-1001`.
- GPX playback reports GPS accuracy "poor"; the app accepts poor fixes (filters jitter and jumps itself).
