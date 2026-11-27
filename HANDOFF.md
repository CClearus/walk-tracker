# Walk Tracker: project handoff

Paste this file into Claude on another device ("read HANDOFF.md and continue") to pick up the work.
Last updated: 2026-11-27.

## What this is
A walk tracker with two parts that work together:
1. **Web app** (phone-first, Thai UI): https://cclearus.github.io/walk-tracker/ (GitHub Pages from `/docs`).
   - **📱 Phone mode (default):** ▶ tracks with the phone's GPS. Walks are saved in the browser's localStorage.
   - **⌚ Garmin mode:** only the watch can start it. The page shows the walk live and can pause/stop it.
2. **Garmin Connect IQ watch app** for a **Venu 4 41mm** (device id `venu441mm`, 390×390 AMOLED, API 6.0):
   START/STOP (+ pause from the website), GPS track, live updates every 3 s, upload at STOP, then the track
   is deleted from the watch to save memory.

Garmin data goes **watch → phone (Bluetooth / Garmin Connect app) → internet → cloud relay ← web app**,
so no PC is needed. `pc/server.py` is an optional local server with the same API.

## User preferences (keep these)
- UI follows the user's mockups: **frame 1** (idle) = full-screen map, white pill top-left, white bottom
  card with 3 big stats (กม. / เวลา / /กม.) and a round dark-green ▶. **Frame 3** (walking) = dark-green
  screen, big timer `00:12:34`, `2.15 km  7'20"/km`, map in a rounded card, round white pause +
  peach stop button. Font: Prompt. Labels in Thai.
- Map: **light green** look. MapLibre GL + OpenFreeMap "liberty" style recoloured in `greenify()`.
  Blue route, green start dot, orange end pin, a Google-Maps-style blue dot with a heading beam.
- Watch: **low memory**. The route is stored compactly and deleted after upload.
- Mainly used on a phone. Testing without USB or a PC.

## Architecture
```
watch app (Monkey C) --HTTPS POST--> cloud relay (Cloudflare Worker + Durable Object) <--fetch-- web app
        ^  reply to /api/live may carry {"cmd":"pause|resume|stop"}  (website buttons -> /api/control)
```
### API (same in `cloud/src/index.js` and `pc/server.py`)
| Method | Path | Who | Body / reply |
|---|---|---|---|
| GET | `/api/ping` | web, no auth | `{app, auth: true}` (finds the server) |
| POST | `/api/auth/signup`, `/api/auth/login` | web, no auth | `{email, password}` → `{token, email}`; errors `bad email`, `weak password` (< 8), `email taken` 409, `wrong email or password` 401, `too many` 429 |
| POST | `/api/auth/logout` · GET `/api/auth/me` | web | – · `{email, watch: owns the watch}` |
| POST | `/api/watch/link` | web | `{key}` = the watch's secret key → this account owns the watch (403 on a wrong key) |
| POST | `/api/hello` | watch, every 4 s while the app is open and not walking | `{gps, state (0 idle..5 failed), bat}` → `{ok, cmd?:"start"}` |
| POST | `/api/live` | watch, every 3 s | `{id, t, dist, lat, lon (deg×1e5 int), spd, hdg, hr, paused}` → `{ok, cmd?}` |
| POST | `/api/walk` | watch at STOP | chunks `{id, seq, total, start, dur, dist, pts:[lat,lon,…]}` (100 points each) |
| POST | `/api/control` | web, watch owner only | `{cmd}`: `start` (queued for the next hello) or pause/resume/stop (next live reply) |
| GET | `/api/live` | web | owner: live session `{id, t, dist, speed, avg, hr, hdg, paused, trail:[[lat,lon]], age, pendingCmd, active}` (if any) + `linked: true, watch: {age, gps, bat, state}, pendingStart`. Other accounts: `{linked: false, watch: null}` |
| GET / POST | `/api/walks` | web | this account's walks `[{id, source: phone\|garmin, start, duration, distance, count}]` / save a phone walk `{id, start, duration, distance, points}` |
| GET / DELETE | `/api/walks/:id?src=phone\|garmin` | web | one walk with `points` / delete |

- **Accounts:** web requests carry `Authorization: Bearer <token>` (401 = signed out). Passwords: PBKDF2-SHA256,
  100k iterations, per-user salt. Sessions last 60 days; only the token's SHA-256 is stored. Login is rate
  limited (10 failures / 15 min per IP and per email); sign-up 10 / hour per IP (cloud only).
- **Watch requests** (`/api/hello`, `/api/walk`, POST `/api/live`) need header **`X-Key`** on the cloud relay. The PC server ignores the key and links the watch with any key.
- One account owns the watch (`owner`). Garmin walks go to the owner's account. The first link moves the Garmin walks saved before accounts existed into that account.
- Cloud storage keys: `user:<email>`, `sess:<sha256(token)>`, `owner`, `live`, `u:<uid>:<phone|garmin>:<id>`. PC: `pc/walks/accounts.json` + `pc/walks/<uid>/<src>-<id>.json` (git-ignored).
- CORS is open (`*`) so GitHub Pages can call either server.
- `id` = walk start time (epoch seconds).

## Files
- `docs/index.html`: the whole web app (single file).
  - `CLOUD_SERVER` constant is the relay URL.
  - **RUNO sign-in screens** (`#auth`: welcome / login / signup / forgot) follow the user's RUNO mockup: pale
    green gradient, "RUNO" wordmark in Mali, Prompt for text, pill buttons. Google buttons and the reset email
    are UI only for now (they show a "not available yet" message).
  - `session` = localStorage `session` `{base, token, email}`; signed in → straight into the app, even offline.
    `api(path)` attaches the token; a 401 calls `signOut()`.
  - `findAuthServer()` (sign-in) tries: saved server (`?server=`) → same origin (PC server) → cloud.
    `findServer()` then checks the session's server and whether this account owns the watch (`gStatus` `nolink`).
  - `?key=` (private link) is stored as `garminKey` and used once to link the watch, then deleted.
  - Phone walks: `phStop` puts the walk in localStorage `walks` (outbox); `syncWalks()` uploads and removes it.
    Logout clears the outbox (with a warning if something is not uploaded yet).
  - Phone tracking: `phStart/onFix/addPoint` (filters: 6 m min step, 12 m/s max, 35 m accuracy), walk in progress kept in localStorage `currentWalk`, Wake Lock.
  - Garmin: `pollGarmin` (1 s live, 5 s idle, paused when the tab is hidden), `gCommand`.
  - Heading: `startCompass` (iOS permission inside the ▶ tap), `currentHeading` (compass → GPS heading → trail bearing).
  - `?demo=1`: fake GPS walking a loop, for PC testing.
- `docs/preview.html`: phone-size frames + Demo GPS toggle.
- `cloud/src/index.js`, `cloud/wrangler.toml`: relay.
  - Worker `walk-tracker` on subdomain `whywyoudo` (Cloudflare account whywyoudo, since 2026-11-28) →
    **https://walk-tracker.whywyoudo.workers.dev**. The old relay `walk-tracker.walk-tracker-relay.workers.dev`
    (another Cloudflare account) still runs the old pre-accounts version and holds the older Garmin walks.
  - One Durable Object `Relay` (SQLite, free plan) holds `live` and `walk:<id>`.
- `source/`
  - `Session.mc`: states IDLE/RECORDING/PAUSED/SENDING/SENT/FAILED; live updates; remote commands; upload.
    `serverUrl()` and `jsonPostOptions()` read the settings `serverUrl`/`apiKey`.
  - `Track.mc`: route as int32 lat/lon×1e5 in ONE ByteArray (8 B/point, cap 1500 points = 12 KB). Halves itself when full. 8 m min step, 12 m/s glitch filter, `breakSegment()` after pause.
  - `WalkView.mc`: screen + touch hit areas.
  - `WalkApp.mc`: app entry.
- `resources/properties/properties.xml` (**git-ignored**: holds the key), `resources/settings/settings.xml`
  (phone-editable Server URL + Key), `properties.example.xml` (template).
- `pc/server.py`: optional local server (Python stdlib, dual-stack IPv4/IPv6, `--lan`). Serves `docs/`.
- `run.bat` (build + server + simulator + preview), `tunnel.bat` (cloudflared quick tunnel), `cloud/login.bat`.

## Secrets (never commit)
| Secret | Where | Notes |
|---|---|---|
| Garmin developer key | `%USERPROFILE%\.garmin\developer_key.der` on the original PC | **Back it up privately.** Store updates must be signed with the same key. |
| Relay API key | Cloudflare secret `API_KEY`; local copies `cloud/.prod-key` and `resources/properties/properties.xml` (both ignored) | To read it on a new device, ask the user (they have the private link). To rotate: new random key → `wrangler secret put` → rebuild watch → new private link. |

Accounts: GitHub `CClearus` (repo `walk-tracker`, public). Cloudflare account owned by the user (wrangler OAuth login).

## Status
**Done and tested** (simulator + headless phone-size browser):
- Watch app: start/stop, pause/resume (watch and web), live updates, chunked upload + memory free.
- Web app: phone mode (demo GPS), Garmin live view, pause/stop relay, history (phone + Garmin), lock-on-start, heading beam.
- Cloud relay deployed and tested end to end: simulator → Cloudflare → page, stop from page.
- GitHub Pages live.
- `bin/WalkTracker.iq` (store package with the cloud URL + key baked in) is built on the original PC.

**Added 2026-11-27** (tested in the simulator, with a fake watch, and against the cloud):
- 📱/⌚ switch on screen 1 (localStorage `srcMode`).
- Garmin ▶ is locked until the watch is connected (hello age < 12 s) and has GPS (≥ POOR), then starts
  the watch remotely.
- The watch says hello every 4 s while its app is open. The status bar shows the real watch state and battery.
- Watch screen: GPS and Web status lights, plain-language problem line.
- Multi-GNSS (`hasConfigurationSupport`: L1+L5 → L1 → GPS+Galileo → GPS) for a faster first fix.

**User's first real-watch test (beta installed):** GPS stayed red (they were indoors), and the upload failed
with -104 (no Bluetooth link to Garmin Connect). Next: retest outdoors with the phone's Garmin Connect
app connected, using the new `WalkTracker.iq` (re-upload as a new beta version).

**Added 2026-11-27/28: RUNO** (accounts, sign-in screens, settings ⚙ with GPS source + map style
green/detailed, running screen in a cream card with a green-frame start/stop transition, pale pause screen,
run summary with a mascot placeholder and a not-yet-working share button, Barlow Condensed numbers).
Deployed to the new relay on 2026-11-28 with a **new key** (`cloud/.prod-key`, on the PC that made it).
Signup works on the free plan (PBKDF2 100k, ~0.5 s). The real watch needs Server URL + Key changed in
Connect IQ → Walk Tracker → Settings (see `GARMIN-TEST.md`). `runo.bat` = test / deploy + push menu.

**Not done yet**
0. Google sign-in (needs a Google Cloud OAuth Client ID; verify the ID token in the Worker) and password reset
   email (needs an email service, e.g. Resend API key as a Worker secret). Terms / privacy pages.
1. Upload `WalkTracker.iq` as a **Beta App** at https://apps.garmin.com/developer/ (the user does this; needs their Garmin login).
2. Test on the **real watch + real phone** (real GPS, compass beam, Bluetooth path, battery).
3. Ideas: watch-side pause button, show watch heart rate in history, export GPX, nicer history screen.

## Lessons learned (avoid repeating)
- **Simulator stuck on a blue triangle** = the app wasn't loaded. **"Signature check failed on file: GARMIN"**: avoid output names starting with "Garmin". Build `bin/WatchApp.prg`.
- `System.getTimer()` goes **negative** after ~25 days of uptime. Only compare differences, and never block on an uninitialised "last press".
- Simulator GPX playback reports accuracy **POOR (2)**. Accept ≥ POOR and filter jitter yourself.
- Simulator `makeWebRequest` to plain http needs `UseHttpsRequirements=0` in `%APPDATA%\Garmin\ConnectIQ\simulator.ini`, else **-1001**. A real watch needs **HTTPS**.
- Simulator keeps app settings: delete `%LOCALAPPDATA%\Temp\com.garmin.connectiq\GARMIN\APPS\SETTINGS\*` after changing property defaults.
- Windows `localhost` tries IPv6 first: an IPv4-only server adds 1–3 s per request. Hence the dual-stack PC server and `127.0.0.1` in watch defaults.
- Monkey C type checker:
  - Request options must be typed (see `jsonPostOptions`).
  - `Dictionary<Object, Object>` for params.
  - `substring` returns nullable.
  - Don't name a method like an API symbol used with `has` (e.g. `vibrate`).
- PowerShell 5:
  - Piping a value to `wrangler secret put` adds a newline (use bash `printf %s`).
  - `Invoke-WebRequest` fails TLS to workers.dev (use `curl`).
  - Commit messages go via `-F file`.
- `wrangler login` waits only ~2 min for the browser "Allow". Run it in the foreground while the user is ready (`cloud/login.bat`).
- Phone GPS on the web needs **https** (GitHub Pages or tunnel). LAN `http://192.168…` cannot use GPS.
- Real watch: `makeWebRequest` code **-104** = BLE_CONNECTION_UNAVAILABLE (Garmin Connect on the phone not
  connected). A watch app's internet always goes through the phone.
- Playwright won't click an `aria-disabled` button (use `force: true` in tests). Real taps still work.
  Buttons inside the draggable sheet must be excluded from its pointer capture.
- Browsers pause page GPS when the phone screen locks. The app uses Wake Lock and keeps the walk in localStorage.

## Setting up another computer
1. **Web / relay work only:** clone `https://github.com/CClearus/walk-tracker`, install Node, `cd cloud && npm install`,
   `npx wrangler login`, then `npx wrangler deploy` for relay changes. Push `docs/` changes to update the site.
2. **Watch app:**
   - Install Java 17, VS Code + Garmin "Monkey C" extension, Connect IQ SDK Manager (log in, download the SDK + Venu 4 41mm device).
   - Copy `developer_key.der` from the original PC.
   - Create `resources/properties/properties.xml` from `properties.example.xml` with the relay URL + key.
   - Build: `monkeyc -f monkey.jungle -d venu441mm -o bin\WatchApp.prg -y <key.der>`; store package with `-e -r -o bin\WalkTracker.iq`.
3. Python 3 is only needed for `pc/server.py` (optional).
