# Testing RUNO with a Garmin watch

Two ways to test, both using the real path **watch → internet → cloud relay → RUNO website**:

- **A. Simulator on the PC.** A fake Venu 4 on your screen walks a recorded route. It talks to the
  same cloud relay as the real watch, so everything except Bluetooth and real GPS is tested.
- **B. The real watch.** The final check, outdoors.

You need two things from setup, kept private (never put them on GitHub or in this file):

| | Where to find it |
|---|---|
| **Relay address** | `https://walk-tracker.<your-subdomain>.workers.dev` (also in `docs/index.html` as `CLOUD_SERVER`) |
| **Relay key** | `cloud/.prod-key` on the PC that set up the relay (git-ignored) |

The **private link** is the website with the key on the end:
`https://cclearus.github.io/walk-tracker/?key=<relay key>`. Opening it once while signed in links the
watch to your RUNO account.

---

## A. Simulator test on the PC

### A1. One-time setup (about 30 minutes)

1. Install **Java 17** (for example Eclipse Temurin 17).
2. Install **VS Code**, then the extension **Monkey C** (by Garmin).
3. Install the **Connect IQ SDK Manager** from https://developer.garmin.com/connect-iq/sdk/.
   Sign in with your Garmin account, download the latest **SDK**, and under **Devices** download
   **Venu 4 41mm**.
4. Developer key, which signs the app:
   - **Testing only:** in VS Code press `Ctrl+Shift+P`, run **Monkey C: Generate a Developer Key**, and
     save it as `%USERPROFILE%\.garmin\developer_key.der`.
   - **To update the beta on the store later:** use the **original** `developer_key.der` from the first
     PC. Store updates must be signed with the same key.
5. Tell the watch app where the relay is. Copy `properties.example.xml` to
   `resources\properties\properties.xml` and fill in your relay address and key:
   ```xml
   <properties>
       <property id="serverUrl" type="string">https://walk-tracker.YOUR-SUBDOMAIN.workers.dev</property>
       <property id="apiKey" type="string">YOUR-RELAY-KEY</property>
   </properties>
   ```
   This file is git-ignored, so the key stays on your PC.

### A2. Run it

1. Double-click **`run.bat`**. It builds the watch app and opens Garmin's **simulator** (a Venu 4 41mm
   on your screen) with Walk Tracker running. The simulated watch uses the same cloud server as the real
   one, so the website sees it the same way. Click the watch's buttons with the mouse, or click the
   screen to "tap".
   - **Heart rate / sensors:** in the simulator menu **Simulation → Activity Data** (or **Sensors**),
     set a heart rate; the website's watch panel shows it.
   - Stuck on a blue triangle? The app didn't load. Close the simulator and run `run.bat` again.
   - The simulator remembers old settings. After changing `properties.xml`, delete
     `%LOCALAPPDATA%\Temp\com.garmin.connectiq\GARMIN\APPS\SETTINGS\*`.
2. Nothing to load: in the simulator the app **makes up its own run**. GPS is green right away, the heart
   rate sits around 70 at rest, and after START it runs laps of an oval around Lumphini Park, Bangkok, at
   about 5'20"–6'20" per km with the heart rate climbing to ~150; pausing slows it down again.
   This only exists in simulator builds (`run.bat`); the real-watch files from `build-watch.bat` don't
   contain it. (`source/SimRun.mc`)
3. On your phone or PC, open **https://cclearus.github.io/walk-tracker/** and **sign in**.
4. Once only: open your **private link** (`…/walk-tracker/?key=…`) while signed in. You should see
   "เชื่อมนาฬิกา Garmin กับบัญชีนี้แล้ว".
5. Tap **⚙** and switch **ติดตามด้วย** to **⌚ Garmin**.
6. The top bar should say **"⌚ นาฬิกาเชื่อมต่อแล้ว · GPS พร้อม"** within a few seconds. The watch app
   says hello every 4 seconds while it is open.
7. Press **▶** on the website. The simulator watch starts recording, and the website slides into the
   running screen and moves along the route.
8. Test the controls from the website:
   - **Pause** shows the pale **หยุดชั่วคราว** screen, and the watch pauses.
   - **กลับต่อ** resumes on both.
   - **จบการวิ่ง** stops. The watch uploads the walk and the website shows the **summary**.
9. Close the summary (×). The walk is in the history list as **⌚ Garmin**.

You can also start and stop from the simulator's START button. The website follows either way.

---

## B. Real watch test

### B1. Put the app on the watch

Double-click **`build-watch.bat`**. It makes two files in `bin\`:

| File | For |
|---|---|
| `WalkTracker.prg` | **USB**: copy it straight onto the watch (no store, no Connect IQ app) |
| `WalkTracker.iq` | **Store**: upload as a beta app |

The server address and key are built into both files from `resources\properties\properties.xml`
(private, git-ignored).

#### Option 1: USB, straight onto the watch (fastest)

1. If the store version of Walk Tracker is on the watch, remove it first: phone **Connect IQ** app →
   **My Device → Walk Tracker → Delete**. Otherwise the two copies clash.
2. Plug the **Venu 4** into the PC with its charging cable. If the watch asks, allow the connection.
3. Open **File Explorer → This PC → Venu 4 → Internal Storage → GARMIN → Apps**.
4. Copy **`bin\WalkTracker.prg`** into that **Apps** folder.
5. Unplug the watch. After a few seconds, **Walk Tracker** is in the watch's app list.

- **Update:** build again and copy the new `.prg` over the old one.
- **Remove:** delete `WalkTracker.prg` from `GARMIN\Apps`.
- A USB-installed app **can't be configured from the phone**: it always uses the address and key it
  was built with. To change them, edit `properties.xml`, build again, and copy again. Skip B2.
- The watch still reaches the internet **through the phone's Garmin Connect app**, so B3 still applies.

#### Option 2: Connect IQ store (beta)

1. https://apps.garmin.com/developer/ → **Upload an App** → `bin\WalkTracker.iq` → tick **Beta App**.
   - Files are signed with the developer key in `%USERPROFILE%\.garmin\developer_key.der`. This PC uses a
     **new** key (made 2026-11-28), so upload it as a **new** beta app, not as an update of the old one
     (the old one was signed with the first PC's key). **Back up this key**: every later update must use it.
   - If the store says the app ID is already used, the app needs a new ID in `manifest.xml`.
2. On the phone, in the **Connect IQ** app (same Garmin account) → **Walk Tracker** → **Install**.
   It syncs to the watch over Bluetooth.

### B2. Point the watch at the relay (store install only; no rebuild needed)

In the phone's **Connect IQ** app → **My Device → Walk Tracker → Settings**:

- **Server URL**: your relay address (`https://walk-tracker.<subdomain>.workers.dev`)
- **Key**: your relay key

Save. The watch picks this up the next time the app opens.

### B3. Phone and website

1. On the phone, the **Garmin Connect** app must be **open in the background and connected** to the watch.
   A watch app reaches the internet only through it.
2. Open **https://cclearus.github.io/walk-tracker/**, **sign in**, open your **private link** once, then
   **⚙ → ⌚ Garmin**.
3. Tip: **Add to Home Screen**, so RUNO opens like an app.

### B4. The run

1. Go **outside** (GPS doesn't work well indoors).
2. Open **Walk Tracker** on the watch. Wait for the **GPS light** to go green and the **Web light**
   to go green.
3. The website bar shows **"นาฬิกาเชื่อมต่อแล้ว · GPS พร้อม · แบต xx%"**.
4. Press **▶** on the website, or **START** on the watch.
5. Walk a few minutes. On the website, check that the timer runs and the map follows you.
6. Test **pause / กลับต่อ / จบการวิ่ง** from the website, and confirm the watch reacts within a few seconds.
7. After stopping, the **summary** shows your route, and the walk is saved in your account (history).

---

## When something doesn't work

| What you see | Meaning | Fix |
|---|---|---|
| Website: **ยังไม่ได้เชื่อมนาฬิกากับบัญชีนี้** | The watch isn't linked to this account | Open the private link while signed in, or ⚙ → **เชื่อมนาฬิกา** and type the key |
| Website: **นาฬิกายังไม่เชื่อมต่อ** | No hello from the watch in the last 12 s | Open Walk Tracker on the watch; check the phone's Garmin Connect app is connected |
| Watch: **Web error -104** | The watch has no Bluetooth link to Garmin Connect | Open Garmin Connect on the phone, turn Bluetooth on, keep the phone near the watch |
| Watch: **401** / Web light never green | Wrong key in the watch settings | Fix **Key** in Connect IQ → Walk Tracker → Settings (no spaces) |
| Simulator: **-1001** | Plain `http://` address with HTTPS required | Use the `https://` relay address (or set `UseHttpsRequirements=0` in `%APPDATA%\Garmin\ConnectIQ\simulator.ini` for the local server) |
| Watch: GPS light stays red | No satellite fix | Go outside, wait 1–2 minutes, keep the watch still |
| Upload failed at STOP | Phone link dropped | Reconnect, then press **RETRY** on the watch; nothing is lost |
| Website login fails right after a deploy | Relay not updated or wrong address | Run `runo.bat` → 2 again; check `CLOUD_SERVER` in `docs/index.html` |
