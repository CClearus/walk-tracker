# Walk Tracker (web app + Garmin Venu 4 41mm)

A phone web app that tracks walks on a light-green map, in two modes:

| | 📱 Phone mode (default) | ⌚ Garmin mode |
|---|---|---|
| Start | ▶ on the web app | **only** START on the watch |
| GPS from | the phone | the watch (live every 3 s) |
| Pause / stop | web app | web app or watch |
| Walks saved | in the phone's browser | on the PC (`pc/walks/`) |
| Needs the PC server | no | yes |

A thin **Garmin status bar** at the top shows the server connection: grey = not set up,
green = connected, green ring = watch walking, yellow = server unreachable. Tap it to set the server address.

```
docs/            the web app (what GitHub Pages publishes)
  index.html       app: both modes, map, history
  preview.html     phone-size frames for testing on the PC (with Demo GPS)
source/          watch app (Monkey C): Session.mc has SERVER_URL at the top
pc/
  server.py        receives watch walks + live updates, relays pause/stop, serves docs/
  walks/           Garmin walks (not uploaded to GitHub, see .gitignore)
  sample-walk.gpx  60-minute fake walk for the simulator
run.bat          build watch app + start server + simulator + preview page
tunnel.bat       free HTTPS address for the PC server (Cloudflare quick tunnel)
```

## Test on the PC
1. `run.bat` opens http://localhost:8765/preview (phone-size frames).
2. **Phone mode:** "Demo GPS" is on by default (a PC has no GPS): press ▶, watch it walk, pause, stop.
   Walks land in the history with 📱.
3. **Garmin mode:** in the simulator load `pc/sample-walk.gpx` (Data Source: FIT/GPX Playable File → Load
   File → ▶ bottom-left), press START on the watch. The page switches to the Garmin screen by itself.

## Test on your phone
Phones only allow GPS on **https://** pages. Two free options:

**A. Quick test, no account: Cloudflare tunnel**
1. Double-click `tunnel.bat`. Wait for a line like `https://some-random-words.trycloudflare.com`.
2. Open that address on your phone (any network, mobile data works too). Both modes work.
3. The address changes every time. Anyone who has it can see your Garmin walks. Close the window to stop.

**B. Permanent free hosting: GitHub Pages** (phone mode works anywhere, even with the PC off)
1. Create a free account at github.com, then a **new public repository** (e.g. `walk-tracker`).
2. Upload this project (`git push`, or drag the files into the GitHub web page). `.gitignore` keeps your
   walks, build output and keys out.
3. Repository → **Settings → Pages** → Source: *Deploy from a branch*, Branch: `main`, folder: **/docs** → Save.
4. After ~1 minute the app is at `https://<your-name>.github.io/walk-tracker/`. Open it on the phone,
   "Add to Home Screen" for an app-like icon.
5. Garmin mode from GitHub Pages: start `tunnel.bat` on the PC, then tap the Garmin status bar and paste
   the tunnel address (or open `…github.io/walk-tracker/?server=https://xxxx.trycloudflare.com`).

**Phone-mode limits (all web apps):** keep the screen on while walking. The app asks the phone to keep
it awake, but if you lock the screen or switch apps, the browser pauses GPS. The walk continues when you
come back, and the timer keeps counting. A walk in progress survives a page reload.

## Garmin details
- Live: the watch sends position, distance, time, speed and heart rate every 3 s (`LIVE_EVERY`).
  The pause / stop buttons on the web queue a command, which rides back to the watch in the reply to its
  next update (≤ 3 s). Paused time and movement are not counted.
- Memory on the watch: the route is packed at 8 bytes/point in one buffer (max 12 KB, thinned if a walk
  is very long), sent in 100-point pieces at STOP, then freed. RETRY resumes a failed upload.
- Simulator: **Settings → Use Device HTTPS Requirements** must be off (already set in
  `%APPDATA%\Garmin\ConnectIQ\simulator.ini`), otherwise sends fail with `-1001`.

### Real watch
Requests from a real watch go through the Garmin Connect app on your phone and **must be HTTPS**.
Put the `tunnel.bat` address into `SERVER_URL` in `source/Session.mc`, build with
**Monkey C: Build for Device**, and copy the `.prg` to `GARMIN\APPS` on the watch over USB.
Quick-tunnel addresses change on every start. For a fixed address, use a free Cloudflare account with a
named tunnel, or host `server.py` on any HTTPS server.
